package main

// 同账号互信 + 连接保活。
//
// 上游核心已经具备「同账号设备自动互信」的信任判定
// (jetty_nat/account_peers.go: RefreshAccountPeers，每 30 秒刷新一次
//  同账号设备列表并写进 a.accountPeers)，但它只解决「信任」，
// 不解决「连接」与「连接断了怎么办」：
//
//   1. 核心的 autoconn 文件（jetty_nat/autoConnect.go）只在启动时读一次，
//      且每个目标「尝试一次」——首次尝试时灯塔还没拿到对端的最新映射地址，
//      就会直接失败并永不重试；
//   2. 打洞链路建立在 UDP 之上，NAT 映射超时后核心会断开
//      ("QUIC 接受流失败: timeout: no recent network activity")，
//      同样没有重连机制。
//
// 所以本文件在 bridge 侧补齐这三件事：
//
//   - peerSyncLoop：定期从官网拉同账号设备列表，写进核心白名单（TrustPeer）
//     与 autoconn 文件（公钥行 = 走灯塔发现 + 打洞）；
//   - keepAliveLoop：定期检查连接状态，对掉线的目标重新发起连接；
//   - judgeLoop：订阅核心的连接审批事件，自动放行白名单内的设备
//     （白名单模式下由核心直接放行，这里只是兜底，防止白名单同步失败时
//      对端接入被 "no online judge client" 卡住）。

import (
	"context"
	"encoding/hex"
	"errors"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	pb "gullix-openwrt/bridge/pb"
)

const (
	// peerSyncInterval 是拉取同账号设备列表并同步白名单/autoconn 的周期。
	// 上游核心内部是 30 秒，这里放慢一点，避免频繁打扰官网接口。
	peerSyncInterval = 60 * time.Second
	// keepAliveInterval 是检查连接状态并重连的周期。
	keepAliveInterval = 30 * time.Second
	// reconnectBackoff 是同一次重连失败后的最小重试间隔，避免疯狂打灯塔。
	reconnectBackoff = 45 * time.Second
)

// peerManager 负责把「同账号的其它设备」变成真实可用的连接。
type peerManager struct {
	srv *server

	mu       sync.Mutex
	lastTry  map[string]time.Time
	peerKeys map[string]string // 公钥 -> 名称（最近一次从官网拉到的）

	stop chan struct{}
	wg   sync.WaitGroup
}

func newPeerManager(s *server) *peerManager {
	return &peerManager{
		srv:      s,
		lastTry:  map[string]time.Time{},
		peerKeys: map[string]string{},
		stop:     make(chan struct{}),
	}
}

// start 启动全部后台任务。
func (m *peerManager) start() {
	m.wg.Add(3)
	go m.peerSyncLoop()
	go m.keepAliveLoop()
	go m.judgeLoop()
}

func (m *peerManager) close() {
	close(m.stop)
	m.wg.Wait()
}

// ---------------------------------------------------------------------------
// 官网：同账号设备列表
// ---------------------------------------------------------------------------

// retryPost 带重试地调用官网接口。
//
// 官网在路由器这类不稳定网络上偶发握手失败（DNS 抖动、链路重连瞬间），
// 而这两个接口都是幂等的 POST，重试没有副作用。
func retryPost(ctx context.Context, p *portalClient, path string, input, output any, attempts int) error {
	var err error
	for i := 0; i < attempts; i++ {
		if i > 0 {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(time.Duration(i) * 2 * time.Second):
			}
		}
		if err = p.post(ctx, path, input, output); err == nil {
			return nil
		}
	}
	return err
}

// accountPeers 返回同一账号下其它设备的「公钥 -> 名称」。
//
// 协议与上游 core/account/client.go 的 Client.Peers 完全一致：
//
//	1. POST {portal}/api/device/challenge  {token, publicKey} -> {challengeId, challenge}
//	2. signature = hex(ed25519.Sign(privateKey, challenge))
//	3. POST {portal}/api/device/account-peers
//	     {token, publicKey, name, challengeId, signature} -> {pubkey: name, ...}
func (s *server) accountPeers(ctx context.Context) (map[string]string, error) {
	cred, err := readAccountFile(s.client.dir)
	if err != nil {
		return nil, err
	}
	if len(cred.Token) != 64 {
		return nil, errors.New("设备激活凭据无效")
	}
	pub, priv, name, err := accountIdentity(s.client.dir)
	if err != nil {
		return nil, err
	}
	if cred.PublicKey != pub {
		return nil, errors.New("激活凭据与本机身份不匹配")
	}

	client, err := newPortalClient(s.portal)
	if err != nil {
		return nil, err
	}

	var ch accountChallenge
	if err = retryPost(ctx, client, "/api/device/challenge", map[string]string{
		"token":     cred.Token,
		"publicKey": pub,
	}, &ch, 3); err != nil {
		return nil, err
	}
	signature, err := signChallenge(priv, ch.Challenge)
	if err != nil {
		return nil, err
	}

	var peers map[string]string
	if err = retryPost(ctx, client, "/api/device/account-peers", map[string]string{
		"token":       cred.Token,
		"publicKey":   pub,
		"name":        name,
		"challengeId": ch.ID,
		"signature":   signature,
	}, &peers, 3); err != nil {
		return nil, err
	}
	if peers == nil {
		return nil, errors.New("同账号设备列表响应无效")
	}
	// 与上游保持一致：只接受合法的 32 字节小写十六进制公钥，且不含本机。
	for key, peerName := range peers {
		decoded, derr := hex.DecodeString(key)
		if derr != nil || len(decoded) != 32 || key != strings.ToLower(key) ||
			key == pub || !validDeviceName(peerName) {
			return nil, errors.New("同账号设备列表响应无效")
		}
	}
	return peers, nil
}

// ---------------------------------------------------------------------------
// 白名单 / autoconn 同步
// ---------------------------------------------------------------------------

// whitelistPath 是核心读取白名单的文件位置（相对核心工作目录）。
func (s *server) whitelistPath() string {
	return filepath.Join(s.client.dir, "config", "whitelist")
}

// autoConnPath 是核心读取自动连接列表的位置（相对核心工作目录）。
func (s *server) autoConnPath() string {
	return filepath.Join(s.client.dir, "config", "autoconn")
}

// trustedPeers 读取当前核心白名单里的公钥集合。
//
// 先读白名单文件，再合并核心内存里的配置：
// 核心刚重启时配置还没加载完，这时文件是唯一可靠的数据源，
// 靠它避免把已信任的设备又当成新设备重复添加。
func (s *server) trustedPeers() map[string]bool {
	out := map[string]bool{}
	if data, err := os.ReadFile(s.whitelistPath()); err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			line = strings.TrimSpace(line)
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			idx := strings.Index(line, "=")
			if idx < 0 {
				continue
			}
			key := strings.TrimSpace(line[:idx])
			if isPeerKey(key) {
				out[key] = true
			}
		}
	}
	if cfg, err := s.coreConfig(); err == nil && cfg != nil {
		for key := range cfg.Whitelist {
			out[key] = true
		}
	}
	return out
}

// trustPeer 把一个公钥写进核心白名单。
// 优先用 TrustPeer RPC（内存与文件同时更新），失败时回退到直接改文件。
func (s *server) trustPeer(key, label string) error {
	cl, err := s.client.client()
	if err != nil {
		return err
	}
	ctx, cancel := s.callContext()
	defer cancel()
	resp, err := cl.TrustPeer(ctx, &pb.TrustPeerRequest{PublicKey: key, Label: label})
	if err == nil && resp != nil && resp.Success {
		return nil
	}
	// 回退：直接写白名单文件（核心启动/重载时会读取）。
	return s.writeWhitelistEntry(key, label)
}

// writeWhitelistEntry 追加一条白名单记录（保留已有内容）。
func (s *server) writeWhitelistEntry(key, label string) error {
	path := s.whitelistPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	existing, _ := os.ReadFile(path)
	text := string(existing)
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if idx := strings.Index(line, "="); idx >= 0 {
			if strings.TrimSpace(line[:idx]) == key {
				return nil // 已存在
			}
		}
	}
	if text != "" && !strings.HasSuffix(text, "\n") {
		text += "\n"
	}
	text += key + " = " + label + "\n"
	return os.WriteFile(path, []byte(text), 0o644)
}

// writeAutoConn 写入自动连接列表。
//
// 只写公钥行：核心会通过灯塔发现对端的最新映射地址并打洞，
// 不写死 IP——NAT 映射会变，写死的地址一旦过期就永远连不上。
//
// 内容没变就不写盘，避免每轮同步都改动文件时间。
func (s *server) writeAutoConn(peers map[string]string) error {
	path := s.autoConnPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	var b strings.Builder
	b.WriteString("# Gullix 自动连接列表（由 gullix-bridge 依据同账号设备自动维护）\n")
	b.WriteString("# 公钥行 = 走灯塔发现 + UDP 打洞连接对端\n")
	keys := make([]string, 0, len(peers))
	for key := range peers {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		label := peers[key]
		if label == "" {
			label = "同账号设备"
		}
		b.WriteString(key + " = " + label + "\n")
	}
	content := b.String()
	if old, err := os.ReadFile(path); err == nil && string(old) == content {
		return nil
	}
	return os.WriteFile(path, []byte(content), 0o644)
}

// ---------------------------------------------------------------------------
// 连接状态
// ---------------------------------------------------------------------------

// peerView 汇总当前的连接情况。
type peerView struct {
	// connected 是已在线的对端（公钥 -> 设备信息）。
	connected map[string]deviceItem
	// discovery 是灯塔等发现服务的公钥（不属于「同账号设备」，不主动连）。
	discovery map[string]bool
	// local 是本机公钥。
	local string
}

// readPeerView 读取核心当前的连接与发现服务信息。
func (s *server) readPeerView(ctx context.Context) (*peerView, error) {
	cl, err := s.client.client()
	if err != nil {
		return nil, err
	}
	resp, err := cl.GetAllConnections(ctx, &pb.GetAllConnectionsRequest{IncludeDiscoveryPresence: true})
	if err != nil {
		return nil, err
	}
	view := &peerView{
		connected: map[string]deviceItem{},
		discovery: map[string]bool{},
	}
	for _, site := range resp.GetDiscoverySites() {
		if site.GetPublicKey() != "" {
			view.discovery[site.GetPublicKey()] = true
		}
	}
	for _, info := range resp.GetList() {
		if info == nil || info.PublicKey == "" {
			continue
		}
		switch strings.ToLower(info.Status) {
		case "online", "connected", "已连接":
			view.connected[info.PublicKey] = deviceItem{
				Name:   info.Name,
				Remote: info.PublicKey,
				Addr:   info.Addr,
				Delay:  info.Delay,
				Online: true,
			}
		}
	}
	if cfg, err := s.coreConfig(); err == nil && cfg != nil {
		view.local = cfg.PublicKey
	}
	return view, nil
}

// ---------------------------------------------------------------------------
// 后台任务
// ---------------------------------------------------------------------------

// peerSyncLoop 定期同步同账号设备到白名单与 autoconn。
func (m *peerManager) peerSyncLoop() {
	defer m.wg.Done()
	ticker := time.NewTicker(peerSyncInterval)
	defer ticker.Stop()
	// 启动后立刻同步一次，别让用户等一分钟。
	m.syncPeers()
	for {
		select {
		case <-m.stop:
			return
		case <-ticker.C:
			m.syncPeers()
		}
	}
}

func (m *peerManager) syncPeers() {
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()

	peers, err := m.srv.accountPeers(ctx)
	if err != nil {
		log.Printf("gullix-bridge: 拉取同账号设备失败: %v", err)
		return
	}
	if len(peers) == 0 {
		return
	}

	m.mu.Lock()
	m.peerKeys = peers
	m.mu.Unlock()

	trusted := m.srv.trustedPeers()
	added := 0
	for key, label := range peers {
		if !trusted[key] {
			if err := m.srv.trustPeer(key, label); err != nil {
				log.Printf("gullix-bridge: 写入白名单失败 %s: %v", shortKey(key), err)
				continue
			}
			added++
		}
	}
	// autoconn 里也要有这些公钥：核心启动时会自动发起连接。
	if err := m.srv.writeAutoConn(peers); err != nil {
		log.Printf("gullix-bridge: 写入 autoconn 失败: %v", err)
	}
	if added > 0 {
		log.Printf("gullix-bridge: 已信任 %d 个同账号设备", added)
	}
}

// keepAliveLoop 定期检查连接，掉线的重新连接。
func (m *peerManager) keepAliveLoop() {
	defer m.wg.Done()
	ticker := time.NewTicker(keepAliveInterval)
	defer ticker.Stop()
	for {
		select {
		case <-m.stop:
			return
		case <-ticker.C:
			m.ensureConnections()
		}
	}
}

func (m *peerManager) ensureConnections() {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	view, err := m.srv.readPeerView(ctx)
	if err != nil {
		return // 核心还没起来或正忙，下一轮再来
	}

	m.mu.Lock()
	targets := make(map[string]string, len(m.peerKeys))
	for key, label := range m.peerKeys {
		targets[key] = label
	}
	m.mu.Unlock()

	// 白名单里手工添加过的设备也要保持连接（灯塔除外）。
	for key := range m.srv.trustedPeers() {
		if key == view.local || view.discovery[key] {
			continue
		}
		if _, ok := targets[key]; !ok {
			targets[key] = "已授权设备"
		}
	}

	cl, err := m.srv.client.client()
	if err != nil {
		return
	}

	for key, label := range targets {
		if key == view.local || view.discovery[key] {
			continue
		}
		if view.connected[key].Online {
			continue
		}
		// 退避：避免刚失败就连着打灯塔。
		m.mu.Lock()
		last, seen := m.lastTry[key]
		m.mu.Unlock()
		if seen && time.Since(last) < reconnectBackoff {
			continue
		}
		m.mu.Lock()
		m.lastTry[key] = time.Now()
		m.mu.Unlock()

		callCtx, callCancel := context.WithTimeout(context.Background(), 15*time.Second)
		resp, err := cl.ToPubKeyConnect(callCtx, &pb.ToPubKeyConnectRequest{PubKey: key})
		callCancel()
		if err != nil {
			log.Printf("gullix-bridge: 连接 %s（%s）失败: %v", shortKey(key), label, err)
			continue
		}
		if resp != nil && !resp.Success {
			log.Printf("gullix-bridge: 连接 %s（%s）被拒: %s", shortKey(key), label, resp.Message)
			continue
		}
		log.Printf("gullix-bridge: 已连接 %s（%s）", shortKey(key), label)
	}
}

// judgeLoop 订阅核心的连接审批事件，自动放行白名单内的设备。
//
// 白名单模式下核心会直接放行白名单内的设备，这个订阅只是兜底：
// 白名单同步失败时，不至于让对端卡在 "no online judge client"。
func (m *peerManager) judgeLoop() {
	defer m.wg.Done()
	for {
		select {
		case <-m.stop:
			return
		default:
		}
		if err := m.judgeSession(); err != nil && !coreNotReady(err) {
			log.Printf("gullix-bridge: 连接审批订阅中断: %v", err)
		}
		select {
		case <-m.stop:
			return
		case <-time.After(10 * time.Second):
		}
	}
}

// coreNotReady 判断错误是不是「核心还没起来」。
// 核心重启期间订阅必然断开，那是正常现象，不必刷日志。
func coreNotReady(err error) bool {
	st, ok := status.FromError(err)
	if !ok {
		return false
	}
	switch st.Code() {
	case codes.Unavailable:
		return true
	}
	return false
}

func (m *peerManager) judgeSession() error {
	cl, err := m.srv.client.client()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		select {
		case <-m.stop:
			cancel()
		case <-ctx.Done():
		}
	}()

	stream, err := cl.BindConnectEvent(ctx)
	if err != nil {
		return err
	}
	for {
		evt, err := stream.Recv()
		if err != nil {
			return err
		}
		if evt == nil {
			continue
		}
		key := peerKeyFromEvent(evt)
		trusted := key != "" && m.srv.trustedPeers()[key]
		if err := stream.Send(&pb.Decision{
			CorrId: evt.CorrId,
			Allow:  trusted,
			Write:  trusted,
			Reason: func() string {
				if trusted {
					return "白名单内设备，自动放行"
				}
				return "不在白名单中"
			}(),
		}); err != nil {
			return err
		}
	}
}

// peerKeyFromEvent 从连接事件里取出对端公钥。
// meta 的键名上游没有保证，这里按「键名像公钥」或「值是 32 字节十六进制」两种方式兜底。
func peerKeyFromEvent(evt *pb.ConnEvent) string {
	for k, v := range evt.GetMeta() {
		lower := strings.ToLower(k)
		if strings.Contains(lower, "pubkey") || strings.Contains(lower, "publickey") {
			if isPeerKey(v) {
				return strings.ToLower(v)
			}
		}
	}
	for _, v := range evt.GetMeta() {
		if isPeerKey(v) {
			return strings.ToLower(v)
		}
	}
	return ""
}

func isPeerKey(v string) bool {
	decoded, err := hex.DecodeString(v)
	return err == nil && len(decoded) == 32
}

func shortKey(key string) string {
	if len(key) <= 12 {
		return key
	}
	return key[:12] + "…"
}

// ---------------------------------------------------------------------------
// HTTP 接口
// ---------------------------------------------------------------------------

// accountPeerItem 是同账号设备列表里的一项。
type accountPeerItem struct {
	PublicKey string `json:"public_key"`
	Name      string `json:"name"`
	Online    bool   `json:"online"`
	Addr      string `json:"addr"`
	Delay     string `json:"delay"`
}

// accountPeersResponse 是 /api/account/peers 的响应。
type accountPeersResponse struct {
	OK    bool              `json:"ok"`
	Error string            `json:"error,omitempty"`
	Peers []accountPeerItem `json:"peers"`
}

// handleAccountPeers 返回同账号下的其它设备及其在线状态。
//
// LuCI 的「同账号设备」区块用它渲染，不再依赖 core 的连接列表
// （没连上时列表是空的，但设备确实在同一个账号下）。
//
// 官网接口要跑一遍 challenge + 签名，往返可能好几秒；LuCI 侧的超时只有 5 秒，
// 所以这里优先返回后台维护的缓存，缓存为空时才实时拉一次。
func (s *server) handleAccountPeers(w http.ResponseWriter, r *http.Request) {
	peers, ok := s.cachedPeers()
	if !ok {
		ctx, cancel := context.WithTimeout(r.Context(), 40*time.Second)
		defer cancel()
		var err error
		peers, err = s.accountPeers(ctx)
		if err != nil {
			writeErr(w, http.StatusBadGateway, err)
			return
		}
	}

	// 在线状态取自 core 的连接列表。
	online := map[string]deviceItem{}
	if view, err := s.readPeerView(r.Context()); err == nil {
		online = view.connected
	}

	out := accountPeersResponse{OK: true, Peers: []accountPeerItem{}}
	keys := make([]string, 0, len(peers))
	for key := range peers {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		item := accountPeerItem{PublicKey: key, Name: peers[key]}
		if dev, found := online[key]; found {
			item.Online = dev.Online
			item.Addr = dev.Addr
			item.Delay = dev.Delay
		}
		out.Peers = append(out.Peers, item)
	}
	writeJSON(w, out)
}

// cachedPeers 返回后台同步到的同账号设备列表。
func (s *server) cachedPeers() (map[string]string, bool) {
	if s.peers == nil {
		return nil, false
	}
	s.peers.mu.Lock()
	defer s.peers.mu.Unlock()
	if len(s.peers.peerKeys) == 0 {
		return nil, false
	}
	out := make(map[string]string, len(s.peers.peerKeys))
	for key, name := range s.peers.peerKeys {
		out[key] = name
	}
	return out, true
}
