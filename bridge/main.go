// gullix-bridge: HTTP/JSON API exposed to LuCI, backed by the real
// gullix-core gRPC control interface (JettyNat.CoreEngine).
//
// Upstream contract (gullix-source/Gullix-core-main):
//
//	service JettyNat.CoreEngine {
//	  rpc GetViewInfo(NullRequest) returns (GetViewInfoResponse);
//	  rpc GetAllConnections(GetAllConnectionsRequest) returns (GetAllConnectionsResponse);
//	  rpc GetOnForwardServers(GetOnForwardServersRequest) returns (GetOnForwardServersResponse);
//	  rpc GetCoreConfig(GetCoreConfigRequest) returns (GetCoreConfigResponse);
//	  ...
//	}
//
// The core listens on 127.0.0.1:9000 in "secure mode":
//   - TLS with an in-memory self-signed certificate that the core exports to
//     <data-dir>/config/control-cert.pem (SAN: DNS localhost, IP 127.0.0.1)
//   - every unary call must carry metadata "x-gullix-key" = [KeyConfig] PassKey
//     from <data-dir>/config/core.ini
//
// See core_grpc/core_api.proto and engine/grpc_server.go upstream.
package main

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"

	"gullix-openwrt/bridge/pb"
)

// version is the upstream Gullix release version, stamped at build time via
// -ldflags "-X main.version=26.3.0" (the full upstream version, e.g. 26.3.0).
var version = "dev"

// platform is the target platform this binary was built for, stamped at build
// time via -ldflags "-X main.platform=linux/arm64"
// (arch names follow the upstream asset naming: amd64 / arm64 / armv7 / x86).
var platform = ""

var (
	corePort = flag.Int("core-port", 9000, "core gRPC port (override core.ini CoreGRPCAddr)")
	listen   = flag.String("listen", "127.0.0.1:8787", "bridge listen address")
	dataDir  = flag.String("data-dir", "/var/lib/gullix", "core data dir")
	coreAddr = flag.String("core-addr", "", "core gRPC address (default: read from core.ini)")
	timeout  = flag.Duration("timeout", 3*time.Second, "gRPC call timeout")
	portal   = flag.String("portal", defaultPortal, "account portal base URL (activation key import)")
)

// ---------------------------------------------------------------------------
// core identity (core.ini)
// ---------------------------------------------------------------------------

type identity struct {
	passKey   string
	publicKey string
	name      string
	addr      string
	whitelist map[string]string
}

// parseINI parses the tiny subset of INI used by core.ini.
func parseINI(path string) (map[string]map[string]string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	out := map[string]map[string]string{}
	section := ""
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, ";") || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.TrimSpace(line[1 : len(line)-1])
			if _, ok := out[section]; !ok {
				out[section] = map[string]string{}
			}
			continue
		}
		idx := strings.Index(line, "=")
		if idx < 0 {
			continue
		}
		key := strings.TrimSpace(line[:idx])
		val := strings.TrimSpace(line[idx+1:])
		val = decodeINIValue(val)
		if _, ok := out[section]; !ok {
			out[section] = map[string]string{}
		}
		out[section][key] = val
	}
	return out, nil
}

// decodeINIValue 还原 ini 值的引号包裹：
//   "…"  双引号形式（上游 desktopinit 初始化时写的就是这种）
//   `…`  反引号形式（上游 devicename.Save 写含 # 的名字时用这种）
// 不剥引号的话，名字会带上引号显示。
func decodeINIValue(val string) string {
	if len(val) >= 2 {
		if val[0] == '`' && val[len(val)-1] == '`' {
			return strings.ReplaceAll(val[1:len(val)-1], "``", "`")
		}
		if val[0] == '"' && val[len(val)-1] == '"' {
			return val[1 : len(val)-1]
		}
	}
	return val
}

func readIdentity(dir string) (*identity, error) {
	ini, err := parseINI(filepath.Join(dir, "config", "core.ini"))
	if err != nil {
		return nil, fmt.Errorf("read core.ini: %w", err)
	}
	keys := ini["KeyConfig"]
	common := ini["CommonConfig"]

	id := &identity{
		passKey:   keys["PassKey"],
		publicKey: keys["PublicKey"],
		name:      common["name"],
		addr:      common["CoreGRPCAddr"],
	}
	if id.addr == "" {
		id.addr = fmt.Sprintf("127.0.0.1:%d", *corePort)
	}
	if id.passKey == "" {
		return nil, fmt.Errorf("core.ini [KeyConfig] PassKey is empty")
	}
	return id, nil
}

// ---------------------------------------------------------------------------
// gRPC client
// ---------------------------------------------------------------------------

type localAuth string

func (k localAuth) GetRequestMetadata(context.Context, ...string) (map[string]string, error) {
	return map[string]string{"x-gullix-key": string(k)}, nil
}

func (localAuth) RequireTransportSecurity() bool { return true }

type coreClient struct {
	mu       sync.Mutex
	conn     *grpc.ClientConn
	certHash string
	passKey  string
	addr     string
	dir      string
}

// client returns a live CoreEngine client. The control certificate is
// regenerated by the core on every start, so the connection is rebuilt
// whenever the certificate on disk changes.
func (c *coreClient) client() (pb.CoreEngineClient, error) {
	certPEM, err := os.ReadFile(filepath.Join(c.dir, "config", "control-cert.pem"))
	if err != nil {
		return nil, fmt.Errorf("core is offline or control certificate is unreadable: %w", err)
	}
	id, err := readIdentity(c.dir)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(certPEM)
	hash := fmt.Sprintf("%x", sum)

	c.mu.Lock()
	defer c.mu.Unlock()

	if c.conn != nil && c.certHash == hash && c.passKey == id.passKey && c.addr == id.addr {
		return pb.NewCoreEngineClient(c.conn), nil
	}
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}

	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(certPEM) {
		return nil, fmt.Errorf("invalid local control certificate format")
	}

	addr := id.addr
	if *coreAddr != "" {
		addr = *coreAddr
	} else if *corePort != 9000 {
		addr = fmt.Sprintf("127.0.0.1:%d", *corePort)
	}

	conn, err := grpc.NewClient("passthrough:///"+addr,
		grpc.WithNoProxy(),
		grpc.WithTransportCredentials(credentials.NewTLS(&tls.Config{
			RootCAs:    roots,
			ServerName: "localhost",
			MinVersion: tls.VersionTLS12,
		})),
		grpc.WithPerRPCCredentials(localAuth(id.passKey)),
	)
	if err != nil {
		return nil, fmt.Errorf("dial core %s: %w", addr, err)
	}

	c.conn = conn
	c.certHash = hash
	c.passKey = id.passKey
	c.addr = id.addr
	return pb.NewCoreEngineClient(conn), nil
}

func (c *coreClient) close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}
}

// ---------------------------------------------------------------------------
// JSON payloads
// ---------------------------------------------------------------------------

type statusResponse struct {
	OK        bool   `json:"ok"`
	Error     string `json:"error,omitempty"`
	Node      string `json:"node"`
	NodeID    string `json:"node_id"`
	Running   bool   `json:"running"`
	Links     int32  `json:"links"`
	Forwards  int32  `json:"forwards"`
	Version   string `json:"version"`
	Platform  string `json:"platform"`
	Product   string `json:"product_version"`
	CoreVer   string `json:"core_version"`
	Network   string `json:"network"`
	UpdatedAt string `json:"updated_at"`
}
type deviceItem struct {
	Name    string `json:"name"`
	Remote  string `json:"remote"`
	Trust   string `json:"trust"`
	Online  bool   `json:"online"`
	Status  string `json:"status"`
	Master  string `json:"master"`
	Addr    string `json:"addr"`
	Delay   string `json:"delay"`
	Forward int32  `json:"forward"`
}

type deviceList struct {
	OK    bool         `json:"ok"`
	Error string       `json:"error,omitempty"`
	Total int          `json:"total"`
	Items []deviceItem `json:"items"`
}

type serviceItem struct {
	Name      string `json:"name"`
	InfoName  string `json:"info_name"`
	Proto     string `json:"proto"`
	Local     string `json:"local_addr"`
	Remote    string `json:"remote"`
	Target    string `json:"target"`
	TargetKey string `json:"target_key"`
	Notice    string `json:"notice"`
	Master    bool   `json:"master"`
}

type serviceList struct {
	OK    bool          `json:"ok"`
	Error string        `json:"error,omitempty"`
	Total int           `json:"total"`
	Items []serviceItem `json:"items"`
}

type configResponse struct {
	OK         bool              `json:"ok"`
	Error      string            `json:"error,omitempty"`
	Name       string            `json:"name"`
	PublicKey  string            `json:"public_key"`
	ListenPort string            `json:"listen_port"`
	DaemonAddr string            `json:"daemon_addr"`
	Whitelist  map[string]string `json:"whitelist"`
	ForwardOn  bool              `json:"forward_on"`
	WhiteList  bool              `json:"whitelist_mode"`
	TunOn      bool              `json:"tun_on"`
}

// ---------------------------------------------------------------------------
// handlers
// ---------------------------------------------------------------------------

type server struct {
	client *coreClient
	portal string
	// peers 维护同账号设备与连接保活；nil 表示尚未启动。
	peers *peerManager
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
}

func writeErr(w http.ResponseWriter, code int, err error) {
	w.WriteHeader(code)
	writeJSON(w, map[string]any{"ok": false, "error": err.Error()})
}

func (s *server) callContext() (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.Background(), *timeout)
}

// coreConfig fetches the core configuration (also used for the whitelist).
func (s *server) coreConfig() (*pb.AppConfigDTO, error) {
	cl, err := s.client.client()
	if err != nil {
		return nil, err
	}
	ctx, cancel := s.callContext()
	defer cancel()
	resp, err := cl.GetCoreConfig(ctx, &pb.GetCoreConfigRequest{})
	if err != nil {
		return nil, err
	}
	if resp == nil || resp.Data == nil {
		return nil, fmt.Errorf("core returned an empty configuration")
	}
	return resp.Data, nil
}

func (s *server) handleStatus(w http.ResponseWriter, _ *http.Request) {
	out := statusResponse{OK: true, UpdatedAt: time.Now().Format(time.RFC3339)}

	cl, err := s.client.client()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	ctx, cancel := s.callContext()
	defer cancel()

	view, err := cl.GetViewInfo(ctx, &pb.NullRequest{})
	if err != nil {
		writeErr(w, http.StatusBadGateway, fmt.Errorf("GetViewInfo: %w", err))
		return
	}
	out.Running = true
	if view != nil {
		out.Links = view.ConnectionNum
		out.Forwards = view.OnForwardNum
		out.Network = view.Network
	}

	if cfg, err := s.coreConfig(); err == nil && cfg != nil {
		out.Node = cfg.Name
		out.NodeID = cfg.PublicKey
	}
	out.Product = version
	out.Platform = platform
	if v, err := s.coreVersion(); err == nil && v != "" {
		out.CoreVer = v
	}
	out.Version = displayVersion(version, platform, out.CoreVer)

	writeJSON(w, out)
}

// displayVersion renders the version string shown in LuCI:
// "Gullix <upstream version> <platform>", e.g. "Gullix 26.3.0 linux/arm64".
//
// The upstream version is stamped in at build time (it is the version of the
// bundled core), the platform is the architecture this binary was built for.
// The core's own build string (e.g. "v0.1.0-dev+g2ca1cdf") is kept in a
// separate field so it is still visible for troubleshooting.
func displayVersion(product, platform, coreVer string) string {
	if product == "" || product == "dev" {
		// Not stamped (local build without -ldflags): fall back to what the
		// running core reports so the page never shows an empty version.
		if coreVer != "" {
			return coreVer
		}
		return "未知"
	}
	v := "Gullix " + product
	if platform != "" {
		v += " " + platform
	}
	return v
}

// coreVersion asks the running core for its build version
// (JettyNat.CoreEngine/GetVersion), e.g. "v26.3 (commit 2ca1cdf)".
func (s *server) coreVersion() (string, error) {
	cl, err := s.client.client()
	if err != nil {
		return "", err
	}
	ctx, cancel := s.callContext()
	defer cancel()
	resp, err := cl.GetVersion(ctx, &pb.NullRequest{})
	if err != nil {
		return "", fmt.Errorf("GetVersion: %w", err)
	}
	if resp == nil || resp.Version == "" {
		return "", fmt.Errorf("core returned an empty version")
	}
	return resp.Version, nil
}

func (s *server) handleDevices(w http.ResponseWriter, _ *http.Request) {
	cl, err := s.client.client()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	ctx, cancel := s.callContext()
	defer cancel()

	resp, err := cl.GetAllConnections(ctx, &pb.GetAllConnectionsRequest{IncludeDiscoveryPresence: true})
	if err != nil {
		writeErr(w, http.StatusBadGateway, fmt.Errorf("GetAllConnections: %w", err))
		return
	}

	trusted := map[string]bool{}
	if cfg, err := s.coreConfig(); err == nil && cfg != nil {
		for k := range cfg.Whitelist {
			trusted[k] = true
		}
	}

	out := deviceList{OK: true, Items: []deviceItem{}}
	if resp != nil {
		out.Total = int(resp.Total)
		for _, info := range resp.List {
			if info == nil {
				continue
			}
			item := deviceItem{
				Name:    info.Name,
				Remote:  info.PublicKey,
				Status:  info.Status,
				Master:  info.MasterName,
				Addr:    info.Addr,
				Delay:   info.Delay,
				Forward: info.ForwardNum,
			}
			item.Trust = "none"
			if trusted[info.PublicKey] {
				item.Trust = "trusted"
			} else if info.MasterName != "" {
				item.Trust = "pending"
			}
			item.Online = strings.EqualFold(info.Status, "online") ||
				strings.EqualFold(info.Status, "connected") ||
				strings.EqualFold(info.Status, "已连接")
			out.Items = append(out.Items, item)
		}
	}
	writeJSON(w, out)
}

func (s *server) handleServices(w http.ResponseWriter, _ *http.Request) {
	cl, err := s.client.client()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	ctx, cancel := s.callContext()
	defer cancel()

	resp, err := cl.GetOnForwardServers(ctx, &pb.GetOnForwardServersRequest{})
	if err != nil {
		writeErr(w, http.StatusBadGateway, fmt.Errorf("GetOnForwardServers: %w", err))
		return
	}

	out := serviceList{OK: true, Items: []serviceItem{}}
	if resp != nil {
		out.Total = int(resp.Total)
		for _, fwd := range resp.List {
			if fwd == nil {
				continue
			}
			remote := fwd.RAddr
			if remote == "" {
				remote = fwd.TargetPublicKey
			}
			out.Items = append(out.Items, serviceItem{
				Name:      fwd.Name,
				InfoName:  fwd.Name,
				Proto:     fwd.Proto,
				Local:     fwd.LAddr,
				Remote:    remote,
				Target:    fwd.TargetName,
				TargetKey: fwd.TargetPublicKey,
				Notice:    fwd.Notice,
				Master:    fwd.Master,
			})
		}
	}
	writeJSON(w, out)
}

// ---------------------------------------------------------------------------
// 服务发布 / 停止 / 删除
// ---------------------------------------------------------------------------

type serviceActionRequest struct {
	TargetName  string `json:"target_name"`
	ForwardName string `json:"forward_name"`
	InfoName    string `json:"info_name"`
	ListenAddr  string `json:"listen_addr"`
	Proto       string `json:"proto"`
	Ports       string `json:"ports"`
	Notice      string `json:"notice"`
	IP          string `json:"ip"`
}

// handleServicePublish 发布一个本地服务（OpenForward）。
//
// 上游 proto: OpenForward(TargetName, ForwardName, ListenAddr) -> BaseResponse
// TargetName 是目标设备名（或公钥），ForwardName 是服务名，ListenAddr 是本机监听地址。
func (s *server) handleServicePublish(w http.ResponseWriter, r *http.Request) {
	var req serviceActionRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, errors.New("请求格式无效"))
		return
	}
	if req.ForwardName == "" || req.ListenAddr == "" {
		writeErr(w, http.StatusBadRequest, errors.New("服务名与监听地址不能为空"))
		return
	}

	cl, err := s.client.client()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	ctx, cancel := s.callContext()
	defer cancel()

	resp, err := cl.OpenForward(ctx, &pb.OpenForwardRequest{
		TargetName:  req.TargetName,
		ForwardName: req.ForwardName,
		ListenAddr:  req.ListenAddr,
	})
	if err != nil {
		writeErr(w, http.StatusBadGateway, fmt.Errorf("OpenForward: %w", err))
		return
	}
	if resp == nil || !resp.Success {
		msg := "服务发布失败"
		if resp != nil && resp.Message != "" {
			msg = resp.Message
		}
		writeErr(w, http.StatusBadGateway, errors.New(msg))
		return
	}
	writeJSON(w, map[string]any{"ok": true, "message": "服务已发布"})
}

// handleServiceStop 停止一个已发布的服务（StopOnForwardServer）。
func (s *server) handleServiceStop(w http.ResponseWriter, r *http.Request) {
	var req serviceActionRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, errors.New("请求格式无效"))
		return
	}
	if req.InfoName == "" || req.ForwardName == "" {
		writeErr(w, http.StatusBadRequest, errors.New("服务标识不能为空"))
		return
	}

	cl, err := s.client.client()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	ctx, cancel := s.callContext()
	defer cancel()

	resp, err := cl.StopOnForwardServer(ctx, &pb.StopOnForwardServerRequest{
		InfoName:    req.InfoName,
		ForwardName: req.ForwardName,
	})
	if err != nil {
		writeErr(w, http.StatusBadGateway, fmt.Errorf("StopOnForwardServer: %w", err))
		return
	}
	if resp == nil || !resp.Success {
		msg := "停止服务失败"
		if resp != nil && resp.Message != "" {
			msg = resp.Message
		}
		writeErr(w, http.StatusBadGateway, errors.New(msg))
		return
	}
	writeJSON(w, map[string]any{"ok": true, "message": "服务已停止"})
}

// handleServiceDelete 删除一个已发布的服务（DeleteForwardServer）。
func (s *server) handleServiceDelete(w http.ResponseWriter, r *http.Request) {
	var req serviceActionRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, errors.New("请求格式无效"))
		return
	}
	if req.ForwardName == "" {
		writeErr(w, http.StatusBadRequest, errors.New("服务名不能为空"))
		return
	}

	cl, err := s.client.client()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	ctx, cancel := s.callContext()
	defer cancel()

	resp, err := cl.DeleteForward(ctx, &pb.DeleteForwardServerRequest{
		ForwardName: []string{req.ForwardName},
	})
	if err != nil {
		writeErr(w, http.StatusBadGateway, fmt.Errorf("DeleteForward: %w", err))
		return
	}
	if resp == nil || !resp.Success {
		msg := "删除服务失败"
		if resp != nil && resp.Message != "" {
			msg = resp.Message
		}
		writeErr(w, http.StatusBadGateway, errors.New(msg))
		return
	}
	writeJSON(w, map[string]any{"ok": true, "message": "服务已删除"})
}

func (s *server) handleConfig(w http.ResponseWriter, _ *http.Request) {
	cfg, err := s.coreConfig()
	if err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	out := configResponse{
		OK:         true,
		Name:       cfg.Name,
		PublicKey:  cfg.PublicKey,
		ListenPort: cfg.ListenPort,
		DaemonAddr: cfg.DaemonAddr,
		Whitelist:  cfg.Whitelist,
		ForwardOn:  cfg.ForwardOn,
		WhiteList:  cfg.WhiteListMode,
		TunOn:      cfg.TunOn,
	}
	writeJSON(w, out)
}

// handleVersion returns bridge build information.
func (s *server) handleVersion(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, map[string]any{
		"ok":       true,
		"version":  version,
		"platform": platform,
		"display":  displayVersion(version, platform, ""),
	})
}

// ---------------------------------------------------------------------------

func main() {
	flag.Parse()

	srv := &server{
		client: &coreClient{dir: *dataDir},
		portal: strings.TrimRight(*portal, "/"),
	}
	defer srv.client.close()

	mux := http.NewServeMux()
	mux.HandleFunc("/api/status", srv.handleStatus)
	mux.HandleFunc("/api/devices", srv.handleDevices)
	mux.HandleFunc("/api/services", srv.handleServices)
	mux.HandleFunc("/api/services/publish", srv.handleServicePublish)
	mux.HandleFunc("/api/services/stop", srv.handleServiceStop)
	mux.HandleFunc("/api/services/delete", srv.handleServiceDelete)
	mux.HandleFunc("/api/config", srv.handleConfig)
	mux.HandleFunc("/api/version", srv.handleVersion)

	// 账号激活（导入官网控制台的 GX1- 激活 Key）
	mux.HandleFunc("/api/account", srv.handleAccountStatus)
	mux.HandleFunc("/api/account/activate", srv.handleAccountActivate)
	mux.HandleFunc("/api/account/verify", srv.handleAccountVerify)
	mux.HandleFunc("/api/account/deactivate", srv.handleAccountDeactivate)
	// 同账号设备列表（官网 /api/device/account-peers）
	mux.HandleFunc("/api/account/peers", srv.handleAccountPeers)

	// 节点名称（写入 core.ini，核心重启后生效）
	mux.HandleFunc("/api/node/name", srv.handleNodeName)

	log.Printf("gullix-bridge %s listening on %s (data-dir %s)", version, *listen, *dataDir)

	// 同账号互信 + 连接保活：定期把同账号设备写进白名单/autoconn，
	// 并对掉线的连接自动重连（核心自身只在启动时尝试一次）。
	peers := newPeerManager(srv)
	srv.peers = peers
	peers.start()
	defer peers.close()

	if err := http.ListenAndServe(*listen, mux); err != nil {
		log.Fatal(err)
	}
}
