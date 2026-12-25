// gullix-bridge: HTTP/JSON API for LuCI -> gRPC core control interface.
//
// Core protobuf service (see proto/core.proto):
//   service Core { rpc Status(Empty) returns (Status); ... }
// Regenerate Go bindings:
//   protoc --go_out=. --go-grpc_out=. proto/core.proto
//
// The HTTP layer below is complete; gRPC calls go through callCore()
// which must be filled with the generated pb client calls.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

// version is stamped at build time via -ldflags "-X main.version=26.3"
var version = "dev"

var (
	corePort  = flag.Int("core-port", 9000, "core gRPC port")
	listen    = flag.String("listen", "127.0.0.1:8787", "bridge listen address")
	dataDir   = flag.String("data-dir", "/var/lib/gullix", "core data dir")
)

var conn *grpc.ClientConn

func dialCore() error {
	c, err := grpc.NewClient(
		fmt.Sprintf("127.0.0.1:%d", *corePort),
		grpc.WithTransportCredentials(insecure.NewCredentials()),
	)
	if err != nil {
		return err
	}
	conn = c
	return nil
}

// callCore performs one gRPC call. Replace body with generated pb calls,
// e.g.: cl := pb.NewCoreClient(conn); return cl.Status(ctx, &pb.Empty{})
func callCore(method string, req, resp any) error {
	// TODO(proto): pb.NewCoreClient(conn).X(ctx, req) -> resp
	return fmt.Errorf("gRPC method %s not bound: run protoc to generate pb bindings", method)
}

type statusResp struct {
	Node      string `json:"node"`
	Running   bool   `json:"running"`
	Links     int    `json:"links"`
	UpdatedAt string `json:"updated_at"`
}

func handleStatus(w http.ResponseWriter, _ *http.Request) {
	var s statusResp
	if err := callCore("Status", nil, &s); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	s.UpdatedAt = time.Now().Format(time.RFC3339)
	writeJSON(w, s)
}

func handleDevices(w http.ResponseWriter, _ *http.Request) {
	var list struct {
		Items []struct {
			Name    string `json:"name"`
			Remote  string `json:"remote"`
			Trust   string `json:"trust"`
			Online  bool   `json:"online"`
		} `json:"items"`
	}
	if err := callCore("ListDevices", nil, &list); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	writeJSON(w, list)
}

func handleServices(w http.ResponseWriter, _ *http.Request) {
	var list struct {
		Items []struct {
			Name    string `json:"name"`
			Proto   string `json:"proto"`
			Local   string `json:"local"`
			Remote  string `json:"remote"`
		} `json:"items"`
	}
	if err := callCore("ListServices", nil, &list); err != nil {
		writeErr(w, http.StatusBadGateway, err)
		return
	}
	writeJSON(w, list)
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, err error) {
	w.WriteHeader(code)
	writeJSON(w, map[string]string{"error": err.Error()})
}

func main() {
	flag.Parse()
	if err := dialCore(); err != nil {
		log.Fatalf("dial core: %v", err)
	}
	defer conn.Close()

	mux := http.NewServeMux()
	mux.HandleFunc("/api/status", handleStatus)
	mux.HandleFunc("/api/devices", handleDevices)
	mux.HandleFunc("/api/services", handleServices)

	log.Printf("gullix-bridge %s listening on %s -> core 127.0.0.1:%d", version, *listen, *corePort)
	if err := http.ListenAndServe(*listen, mux); err != nil {
		log.Fatal(err)
	}
}
