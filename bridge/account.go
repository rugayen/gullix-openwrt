package main

// Account activation (upstream "官网激活 Key" import).
//
// Upstream contract (gullix-source/Gullix-core-main/account/client.go):
//
//	Activate(ctx, dir, key):
//	  1. key must be 68 chars, "GX1-" prefixed
//	  2. identity(dir)  -> core.ini [KeyConfig] PublicKey/PrivateKey + [CommonConfig] name
//	  3. POST {portal}/api/device/challenge  {key, publicKey}          -> {challengeId, challenge}
//	  4. signature = hex(ed25519.Sign(privateKey, challenge))
//	  5. POST {portal}/api/device/activate   {key, publicKey, name, challengeId, signature}
//	     -> {name, username, publicKey, activatedAt, token}
//	  6. write <dir>/config/account.json (0600)
//
// The upstream node package ships gullix-core / gullix-init / gullix-tui only,
// and the TUI exposes ":activate" interactively. There is no unattended CLI,
// so the OpenWrt package drives the same protocol from the bridge and the
// LuCI page calls the bridge.
//
// The core itself reads <data-dir>/config/account.json (see upstream
// account.Client.validationProof and load.Load -> RefreshAccountPeers), so the
// file written here is exactly the file the core expects.

import (
	"context"
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"
)

// ---------------------------------------------------------------------------
// portal client
// ---------------------------------------------------------------------------

const defaultPortal = "https://2t2t.top"

type portalClient struct {
	base string
	http *http.Client
}

// newPortalClient mirrors upstream account.NewClient: HTTPS only, except for
// loopback development hosts. Redirects are rejected so an activation key or
// device token is never replayed to another destination.
func newPortalClient(base string) (*portalClient, error) {
	u, err := url.Parse(base)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, errors.New("官网地址无效")
	}
	if u.Scheme != "https" && !(u.Scheme == "http" && (u.Hostname() == "127.0.0.1" || u.Hostname() == "localhost" || u.Hostname() == "::1")) {
		return nil, errors.New("官网认证必须使用 HTTPS")
	}
	return &portalClient{
		base: strings.TrimRight(base, "/"),
		http: &http.Client{
			Timeout: 15 * time.Second,
			// 直连，不读取环境变量里的 HTTP(S)_PROXY：
			// 路由器上常有透明代理（fake-ip / TUN），走显式代理反而会失败。
			Transport: &http.Transport{
				Proxy:                 nil,
				DialContext:           (&net.Dialer{Timeout: 10 * time.Second}).DialContext,
				TLSHandshakeTimeout:   10 * time.Second,
				ResponseHeaderTimeout: 15 * time.Second,
				ForceAttemptHTTP2:     true,
			},
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return errors.New("认证请求不允许重定向")
			},
		},
	}, nil
}

type portalError struct {
	status  int
	message string
}

func (e *portalError) Error() string { return e.message }

func (p *portalClient) post(ctx context.Context, path string, input, output any) error {
	body, err := json.Marshal(input)
	if err != nil {
		return err
	}
	req, err := http.NewRequest("POST", p.base+path, strings.NewReader(string(body)))
	if err != nil {
		return err
	}
	req = req.WithContext(ctx)
	req.Header.Set("Content-Type", "application/json")

	resp, err := p.http.Do(req)
	if err != nil {
		return errors.New("无法连接官网认证服务，请检查网络后重试")
	}
	defer resp.Body.Close()

	data, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return errors.New("官网认证响应无效")
	}
	if resp.StatusCode != http.StatusOK {
		var e struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(data, &e)
		if e.Error == "" {
			e.Error = fmt.Sprintf("官网认证失败（HTTP %d）", resp.StatusCode)
		}
		return &portalError{status: resp.StatusCode, message: e.Error}
	}
	if err = json.Unmarshal(data, output); err != nil {
		return errors.New("官网认证响应格式无效")
	}
	return nil
}

// ---------------------------------------------------------------------------
// identity + credential
// ---------------------------------------------------------------------------

type accountCredential struct {
	Name        string `json:"name"`
	Username    string `json:"username"`
	PublicKey   string `json:"publicKey"`
	ActivatedAt string `json:"activatedAt"`
	Token       string `json:"token"`
}

type accountChallenge struct {
	ID        string `json:"challengeId"`
	Challenge string `json:"challenge"`
}

// accountIdentity reads the local node identity out of core.ini.
func accountIdentity(dir string) (pub, priv, name string, err error) {
	ini, e := parseINI(filepath.Join(dir, "config", "core.ini"))
	if e != nil {
		return "", "", "", errors.New("读取本机身份失败，请确认核心已初始化")
	}
	keys := ini["KeyConfig"]
	common := ini["CommonConfig"]
	pub = keys["PublicKey"]
	priv = keys["PrivateKey"]
	name = common["name"]
	if len(pub) != 64 || len(priv) != 128 {
		return "", "", "", errors.New("本机身份格式无效")
	}
	return pub, priv, name, nil
}

// signChallenge mirrors upstream auth.SignChallenge: hex encoded Ed25519
// signature over the raw challenge bytes.
func signChallenge(privateKeyHex, challenge string) (string, error) {
	privBytes, err := hex.DecodeString(privateKeyHex)
	if err != nil || len(privBytes) != ed25519.PrivateKeySize {
		return "", errors.New("无效的私钥")
	}
	signature := ed25519.Sign(ed25519.PrivateKey(privBytes), []byte(challenge))
	return hex.EncodeToString(signature), nil
}

// validDeviceName mirrors upstream devicename.Valid.
func validDeviceName(name string) bool {
	return name != "" && name != "null" && strings.TrimSpace(name) == name &&
		utf8.RuneCountInString(name) <= 64 &&
		!strings.ContainsAny(name, "|\r\n\x00=[];")
}

// ---------------------------------------------------------------------------
// account.json (the file the core reads)
// ---------------------------------------------------------------------------

func accountPath(dir string) string {
	return filepath.Join(dir, "config", "account.json")
}

func readAccountFile(dir string) (*accountCredential, error) {
	data, err := os.ReadFile(accountPath(dir))
	if err != nil {
		return nil, err
	}
	var cred accountCredential
	if err := json.Unmarshal(data, &cred); err != nil {
		return nil, errors.New("设备激活凭据无效")
	}
	return &cred, nil
}

// writeAccountFile stores the credential atomically with 0600 permissions.
func writeAccountFile(dir string, cred *accountCredential) error {
	data, err := json.Marshal(cred)
	if err != nil {
		return err
	}
	path := accountPath(dir)
	f, err := os.CreateTemp(filepath.Dir(path), ".account-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if err = f.Chmod(0600); err == nil {
		_, err = f.Write(data)
	}
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp, path)
}

// saveCoreName updates [CommonConfig] name in core.ini, mirroring upstream
// devicename.Save: every other setting is preserved byte for byte.
//
// The quoting follows upstream gopkg.in/ini.v1 semantics: a value containing
// '#' or ';' must be wrapped in backticks, otherwise the ini parser treats
// the rest of the line as a comment and the core only sees the part before
// '#'. Upstream devicename.Save uses the ini library, which does exactly that.
func saveCoreName(dir, name string) error {
	if !validDeviceName(name) {
		return errors.New("设备名称无效")
	}
	path := filepath.Join(dir, "config", "core.ini")
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	lines := strings.Split(string(raw), "\n")
	section := ""
	changed := false
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]") {
			section = strings.TrimSpace(trimmed[1 : len(trimmed)-1])
			continue
		}
		if section != "CommonConfig" {
			continue
		}
		key, _, ok := splitINIKey(trimmed)
		if !ok || !strings.EqualFold(key, "name") {
			continue
		}
		lines[i] = "name = " + encodeINIValue(name)
		changed = true
		break
	}
	if !changed {
		return errors.New("核心配置缺少节点名称")
	}
	out := strings.Join(lines, "\n")
	f, err := os.CreateTemp(filepath.Dir(path), ".core-name-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if err = f.Chmod(0600); err == nil {
		_, err = f.WriteString(out)
	}
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp, path)
}

// encodeINIValue quotes an ini value the way gopkg.in/ini.v1 does:
// values containing '#' or ';' are wrapped in backticks, everything else is
// written as a plain (unquoted) value.
func encodeINIValue(value string) string {
	if strings.ContainsAny(value, "#;") {
		return "`" + strings.ReplaceAll(value, "`", "``") + "`"
	}
	return value
}

// splitINIKey splits "key = value" into its key and raw value.
func splitINIKey(line string) (key, value string, ok bool) {
	idx := strings.Index(line, "=")
	if idx < 0 {
		return "", "", false
	}
	return strings.TrimSpace(line[:idx]), strings.TrimSpace(line[idx+1:]), true
}

// deviceTag mirrors upstream devicename.Tagged: the display name is the base
// name plus an "#username" tag, truncated so the whole value stays within
// devicename.MaxRunes runes.
func deviceTag(base, username string) string {
	base = strings.TrimSpace(strings.SplitN(base, "#", 2)[0])
	if base == "" {
		base = "我的OpenWrt路由器"
	}
	tag := ""
	if username != "" {
		tag = "#" + username
	}
	room := 64 - utf8.RuneCountInString(tag)
	if room < 1 {
		return ""
	}
	r := []rune(base)
	if len(r) > room {
		r = r[:room]
	}
	return strings.TrimSpace(string(r)) + tag
}

// baseDeviceName strips the account tag from a display name.
func baseDeviceName(name string) string {
	return strings.TrimSpace(strings.SplitN(name, "#", 2)[0])
}

// ---------------------------------------------------------------------------
// handlers
// ---------------------------------------------------------------------------

type accountStatusResponse struct {
	OK          bool   `json:"ok"`
	Error       string `json:"error,omitempty"`
	Warning     string `json:"warning,omitempty"`
	Activated   bool   `json:"activated"`
	Username    string `json:"username"`
	Name        string `json:"name"`
	ActivatedAt string `json:"activated_at"`
	PublicKey   string `json:"public_key"`
	// PortalName 是官网那边登记的设备名。它可能是这台设备首次激活时的旧名，
	// 与本机当前的名字不一致；只用于提示，不会覆盖本机名称。
	PortalName string `json:"portal_name,omitempty"`
}

// handleAccountDeactivate unbinds this device from the account.
//
// The portal exposes no revoke endpoint (upstream only talks to
// /api/device/challenge, /activate, /validate and /account-peers), so the
// unbinding is done locally:
//   - the credential file is removed, so the core stops reporting telemetry
//     and stops pulling the account's other devices in as peers;
//   - the "#username" tag is stripped from the device name in core.ini.
//
// The device record on the portal side can only be removed from the web
// console; the local side is fully released here.
func (s *server) handleAccountDeactivate(w http.ResponseWriter, _ *http.Request) {
	cred, err := readAccountFile(s.client.dir)
	if err != nil {
		writeErr(w, http.StatusBadRequest, errors.New("此设备尚未激活，无需解绑"))
		return
	}

	// 移除凭据：核心下次读取时就没有账号信息了
	if err = os.Remove(accountPath(s.client.dir)); err != nil && !os.IsNotExist(err) {
		writeErr(w, http.StatusInternalServerError, errors.New("删除激活凭据失败: "+err.Error()))
		return
	}

	// 去掉设备名里的 #账号 后缀，恢复成未激活时的样子
	_, _, name, err := accountIdentity(s.client.dir)
	if err == nil {
		if base := baseDeviceName(name); base != "" && base != name {
			if err = saveCoreName(s.client.dir, base); err != nil {
				writeErr(w, http.StatusInternalServerError, errors.New("已解绑，但恢复设备名称失败: "+err.Error()))
				return
			}
		}
	}

	writeJSON(w, accountStatusResponse{
		OK:        true,
		Activated: false,
		Username:  cred.Username,
		Name:      baseDeviceName(name),
	})
}

// handleNodeName renames this device.
//
// Upstream stores the display name in core.ini ([CommonConfig] name) and
// tags it with the account username ("base#user"). Renaming therefore has to
// write core.ini, not just the UCI setting, and the core has to pick the new
// name up from there.
func (s *server) handleNodeName(w http.ResponseWriter, r *http.Request) {
	name, err := readNodeName(r)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}

	// 账号已绑定时保留 #用户名 后缀（与上游 devicename.Tagged 一致）
	username := ""
	if cred, err := readAccountFile(s.client.dir); err == nil {
		username = cred.Username
	}
	full := deviceTag(name, username)
	if full == "" || !validDeviceName(full) {
		writeErr(w, http.StatusBadRequest, errors.New("设备名称无效（最多 64 个字符，且不能包含 | = [ ] ; 等符号）"))
		return
	}

	if err = saveCoreName(s.client.dir, full); err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}

	// 凭据里的名字也跟着更新，保持与 core.ini 一致
	if cred, err := readAccountFile(s.client.dir); err == nil && cred.Name != full {
		cred.Name = full
		_ = writeAccountFile(s.client.dir, cred)
	}

	writeJSON(w, map[string]any{
		"ok":   true,
		"name": full,
		"base": baseDeviceName(full),
	})
}

// readNodeName accepts the name as JSON ({"name": "..."}) or as a
// urlencoded form field (name=...).
func readNodeName(r *http.Request) (string, error) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 8<<10))
	if err != nil {
		return "", errors.New("读取设备名称失败")
	}
	raw := strings.TrimSpace(string(body))
	if raw == "" {
		return "", errors.New("请输入设备名称")
	}
	if strings.HasPrefix(raw, "{") {
		var payload struct {
			Name string `json:"name"`
		}
		if err := json.Unmarshal([]byte(raw), &payload); err != nil {
			return "", errors.New("设备名称请求格式无效")
		}
		return strings.TrimSpace(payload.Name), nil
	}
	if idx := strings.Index(raw, "="); idx >= 0 {
		key := strings.TrimSpace(raw[:idx])
		value := raw[idx+1:]
		if strings.Contains(value, "&") {
			value = strings.SplitN(value, "&", 2)[0]
		}
		if key == "name" {
			decoded, err := url.QueryUnescape(value)
			if err != nil {
				return "", errors.New("设备名称请求格式无效")
			}
			return strings.TrimSpace(decoded), nil
		}
	}
	return raw, nil
}

// handleAccountStatus reports the local activation state.
func (s *server) handleAccountStatus(w http.ResponseWriter, _ *http.Request) {
	out := accountStatusResponse{OK: true}
	pub, _, _, err := accountIdentity(s.client.dir)
	if err == nil {
		out.PublicKey = pub
	}
	cred, err := readAccountFile(s.client.dir)
	if err != nil {
		writeJSON(w, out)
		return
	}
	out.Activated = true
	out.Username = cred.Username
	out.Name = cred.Name
	out.ActivatedAt = cred.ActivatedAt
	writeJSON(w, out)
}

// handleAccountActivate imports an activation key and binds this device.
func (s *server) handleAccountActivate(w http.ResponseWriter, r *http.Request) {
	key, err := readActivationKey(r)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	if len(key) != 68 || !strings.HasPrefix(key, "GX1-") {
		writeErr(w, http.StatusBadRequest, errors.New("激活 Key 格式无效，应为 GX1- 开头的 68 位字符串"))
		return
	}
	pub, priv, name, err := accountIdentity(s.client.dir)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}

	client, err := newPortalClient(s.portal)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()

	var ch accountChallenge
	if err = client.post(ctx, "/api/device/challenge", map[string]string{
		"key":       key,
		"publicKey": pub,
	}, &ch); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	if ch.Challenge == "" || ch.ID == "" {
		writeErr(w, http.StatusBadGateway, errors.New("官网认证响应无效"))
		return
	}

	signature, err := signChallenge(priv, ch.Challenge)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}

	var cred accountCredential
	if err = client.post(ctx, "/api/device/activate", map[string]string{
		"key":         key,
		"publicKey":   pub,
		"name":        name,
		"challengeId": ch.ID,
		"signature":   signature,
	}, &cred); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	if cred.PublicKey != pub || len(cred.Token) != 64 || cred.Username == "" {
		writeErr(w, http.StatusBadGateway, errors.New("设备绑定响应无效"))
		return
	}

	if err = writeAccountFile(s.client.dir, &cred); err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}

	warning := ""
	// 官网在 /api/device/activate 的响应里会回传设备名，但那是它**首次激活时
	// 登记的旧名**（用户后来在设置页改过名字的话，这里会是老名字）。
	// 直接采用会把用户改好的名字冲掉，所以本地名字优先：
	// 只有本地还没有名字时，才退而采用官网回传的名字。
	base := baseDeviceName(name)
	if base == "" {
		base = baseDeviceName(cred.Name)
	}
	if base != "" {
		tagged := deviceTag(base, cred.Username)
		if tagged != "" {
			ok := true
			if tagged != name {
				if err = saveCoreName(s.client.dir, tagged); err != nil {
					warning = "绑定成功，但设备名称保存失败: " + err.Error()
					ok = false
				}
			}
			if ok {
				cred.Name = tagged
				_ = writeAccountFile(s.client.dir, &cred)
			}
		}
	}

	out := accountStatusResponse{
		OK:          true,
		Activated:   true,
		Username:    cred.Username,
		Name:        cred.Name,
		ActivatedAt: cred.ActivatedAt,
		PublicKey:   pub,
	}
	if warning != "" {
		out.Warning = warning
	}
	writeJSON(w, out)
}

// handleAccountVerify re-checks the binding against the portal, mirroring
// upstream account.Client.Check.
func (s *server) handleAccountVerify(w http.ResponseWriter, r *http.Request) {
	cred, err := readAccountFile(s.client.dir)
	if err != nil {
		writeErr(w, http.StatusBadRequest, errors.New("此设备尚未激活，请先导入官网控制台中的激活 Key"))
		return
	}
	if len(cred.Token) != 64 {
		writeErr(w, http.StatusBadRequest, errors.New("设备激活凭据无效，请重新导入激活 Key"))
		return
	}
	pub, priv, name, err := accountIdentity(s.client.dir)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	if cred.PublicKey != pub {
		writeErr(w, http.StatusBadRequest, errors.New("激活凭据与本机身份不匹配"))
		return
	}

	client, err := newPortalClient(s.portal)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()

	var ch accountChallenge
	if err = client.post(ctx, "/api/device/challenge", map[string]string{
		"token":     cred.Token,
		"publicKey": pub,
	}, &ch); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	signature, err := signChallenge(priv, ch.Challenge)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}
	var status struct {
		Name        string `json:"name"`
		Username    string `json:"username"`
		PublicKey   string `json:"publicKey"`
		ActivatedAt string `json:"activatedAt"`
	}
	if err = client.post(ctx, "/api/device/validate", map[string]string{
		"token":       cred.Token,
		"publicKey":   pub,
		"name":        name,
		"challengeId": ch.ID,
		"signature":   signature,
	}, &status); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	if status.PublicKey != pub {
		writeErr(w, http.StatusBadGateway, errors.New("设备认证响应与本机身份不匹配"))
		return
	}
	// 同理：官网 /api/device/validate 回传的 name 是它那边登记的名字，
	// 可能还是首次激活时的旧名。本地名字优先，避免用户改好的名字被冲掉。
	base := baseDeviceName(name)
	if base == "" {
		base = baseDeviceName(status.Name)
	}
	tagged := ""
	if base != "" {
		tagged = deviceTag(base, status.Username)
	}
	if tagged != "" && tagged != name {
		if err = saveCoreName(s.client.dir, tagged); err != nil {
			writeErr(w, http.StatusInternalServerError, errors.New("绑定有效，但设备名称保存失败: "+err.Error()))
			return
		}
	}
	writeJSON(w, accountStatusResponse{
		OK:          true,
		Activated:   true,
		Username:    status.Username,
		Name:        tagged,
		ActivatedAt: status.ActivatedAt,
		PublicKey:   pub,
		// 官网那边登记的设备名（可能与本机不同，仅用于提示，不覆盖本机）
		PortalName: status.Name,
	})
}

// readActivationKey accepts the key as JSON ({"key": "..."}) or as a
// urlencoded form field (key=...), so the LuCI controller can use either
// transport.
func readActivationKey(r *http.Request) (string, error) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 8<<10))
	if err != nil {
		return "", errors.New("读取激活 Key 失败")
	}
	raw := strings.TrimSpace(string(body))
	if raw == "" {
		return "", errors.New("请输入激活 Key")
	}
	if strings.HasPrefix(raw, "{") {
		var payload struct {
			Key string `json:"key"`
		}
		if err := json.Unmarshal([]byte(raw), &payload); err != nil {
			return "", errors.New("激活 Key 请求格式无效")
		}
		return strings.TrimSpace(payload.Key), nil
	}
	if idx := strings.Index(raw, "="); idx >= 0 {
		name := strings.TrimSpace(raw[:idx])
		value := raw[idx+1:]
		if strings.Contains(value, "&") {
			value = strings.SplitN(value, "&", 2)[0]
		}
		if name == "key" {
			decoded, err := url.QueryUnescape(value)
			if err != nil {
				return "", errors.New("激活 Key 请求格式无效")
			}
			return strings.TrimSpace(decoded), nil
		}
	}
	return raw, nil
}
