// apitest: 上游客户端功能模拟工具（测试用，不随包发布）。
//
// 上游 Linux 客户端（Flutter 桌面版）无法跑在 OpenWrt 上（无 GTK 运行时），
// 但它做的所有事最终都落在 core gRPC 的这几个 RPC 上：
//
//	OpenForward          建转发（桌面端「添加转发」）
//	GetOnForwardServers  列出本机发布的转发
//	GetInfoForwards      列出对端发布的转发（「访问中的服务」）
//	DeleteForward        删转发
//	ToPubKeyConnect      连接对端
//
// 本工具直接调这些 RPC，用来验证：转发建好后，LuCI 的服务卡片能否正确显示、
// 对端能否真的通过 P2P 隧道访问到本机服务。
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"

	pb "gullix-openwrt/bridge/pb"
)

var (
	dataDir  = flag.String("data-dir", "/etc/gullix", "core data dir")
	coreAddr = flag.String("core-addr", "127.0.0.1:9000", "core gRPC address")
	action   = flag.String("action", "list", "list | forward | unforward | connect")
	target   = flag.String("target", "", "peer device name (for forward)")
	name     = flag.String("name", "", "forward name")
	listen   = flag.String("listen", "127.0.0.1:8080", "local listen address")
	pubKey   = flag.String("pubkey", "", "peer public key (for connect)")
)

type authKey string

func (a authKey) GetRequestMetadata(context.Context, ...string) (map[string]string, error) {
	return map[string]string{"x-gullix-key": string(a)}, nil
}

func (authKey) RequireTransportSecurity() bool { return true }

func main() {
	flag.Parse()

	passKey, err := readPassKey(*dataDir)
	if err != nil {
		log.Fatal(err)
	}
	certPEM, err := os.ReadFile(filepath.Join(*dataDir, "config", "control-cert.pem"))
	if err != nil {
		log.Fatal(err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(certPEM) {
		log.Fatal("invalid control certificate")
	}

	conn, err := grpc.NewClient("passthrough:///"+*coreAddr,
		grpc.WithNoProxy(),
		grpc.WithTransportCredentials(credentials.NewTLS(&tls.Config{
			RootCAs:    roots,
			ServerName: "localhost",
			MinVersion: tls.VersionTLS12,
		})),
		grpc.WithPerRPCCredentials(authKey(passKey)),
	)
	if err != nil {
		log.Fatal(err)
	}
	defer conn.Close()
	engine := pb.NewCoreEngineClient(conn)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	switch *action {
	case "list":
		// 本机发布的转发
		resp, err := engine.GetOnForwardServers(ctx, &pb.GetOnForwardServersRequest{})
		if err != nil {
			log.Fatal(err)
		}
		fmt.Printf("本机发布 %d 条:\n", resp.GetTotal())
		for _, f := range resp.GetList() {
			fmt.Printf("  - %s | %s | 本地 %s | 对端 %s | 通知 %s\n",
				f.GetName(), f.GetProto(), f.GetLAddr(), f.GetRAddr(), f.GetNotice())
		}
		// 对端发布的转发（「访问中的服务」）：Name 是对端设备名
		if *target != "" {
			resp2, err := engine.GetInfoForwards(ctx, &pb.GetInfoByNameRequest{Name: *target})
			if err != nil {
				log.Fatal(err)
			}
			fmt.Printf("访问中（对端 %s）%d 条:\n", *target, len(resp2.GetList()))
			for _, f := range resp2.GetList() {
				fmt.Printf("  - %s | %s | 本地 %s | 通知 %s\n",
					f.GetName(), f.GetProto(), f.GetLAddr(), f.GetNotice())
			}
		}

	case "forward":
		if *target == "" || *name == "" {
			log.Fatal("-target（对端设备名）与 -name 必填")
		}
		resp, err := engine.OpenForward(ctx, &pb.OpenForwardRequest{
			TargetName:  *target,
			ForwardName: *name,
			ListenAddr:  *listen,
		})
		if err != nil {
			log.Fatal(err)
		}
		fmt.Printf("建转发: success=%v message=%s\n", resp.GetSuccess(), resp.GetMessage())

	case "unforward":
		if *name == "" {
			log.Fatal("-name 必填")
		}
		resp, err := engine.DeleteForward(ctx, &pb.DeleteForwardServerRequest{ForwardName: []string{*name}})
		if err != nil {
			log.Fatal(err)
		}
		fmt.Printf("删转发: success=%v message=%s\n", resp.GetSuccess(), resp.GetMessage())

	case "connect":
		if *pubKey == "" {
			log.Fatal("-pubkey 必填")
		}
		resp, err := engine.ToPubKeyConnect(ctx, &pb.ToPubKeyConnectRequest{PubKey: *pubKey})
		if err != nil {
			log.Fatal(err)
		}
		fmt.Printf("连接: success=%v message=%s\n", resp.GetSuccess(), resp.GetMessage())

	default:
		log.Fatalf("未知 action: %s", *action)
	}

}

// readPassKey 从 core.ini 的 [KeyConfig] 段读 PassKey。
func readPassKey(dir string) (string, error) {
	data, err := os.ReadFile(filepath.Join(dir, "config", "core.ini"))
	if err != nil {
		return "", err
	}
	inKey := false
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "[") {
			inKey = strings.EqualFold(line, "[KeyConfig]")
			continue
		}
		if inKey && strings.HasPrefix(line, "PassKey") {
			parts := strings.SplitN(line, "=", 2)
			if len(parts) == 2 {
				return strings.TrimSpace(parts[1]), nil
			}
		}
	}
	return "", fmt.Errorf("core.ini 里没有 [KeyConfig] PassKey")
}
