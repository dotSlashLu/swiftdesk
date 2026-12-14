// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

package server_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/swiftdesk/relay/internal/auth"
	"github.com/swiftdesk/relay/internal/server"
	"github.com/swiftdesk/relay/internal/ws"
)

func TestZeroKnowledgeRelayRegistrationAndSplice(t *testing.T) {
	relay := server.New(server.Config{
		Authorizer: auth.StaticTokenAuthorizer{ExpectedToken: "secret-pan1c-token"},
	})
	ts := httptest.NewServer(relay.Handler())
	defer ts.Close()
	addr := strings.TrimPrefix(ts.URL, "http://")

	// 1. Host registers with Ed25519 proof-of-possession.
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	expectedID, err := auth.DeriveDeviceID(pub)
	if err != nil {
		t.Fatal(err)
	}

	hostCtrl, err := ws.Dial(addr, "/v1/register", nil, 64*1024)
	if err != nil {
		t.Fatalf("host dial /v1/register failed: %v", err)
	}
	defer hostCtrl.Close()

	_, challengeRaw, err := hostCtrl.ReadMessage()
	if err != nil {
		t.Fatalf("read challenge: %v", err)
	}
	var challenge struct {
		Type  string `json:"type"`
		Nonce string `json:"nonce"`
	}
	if err := json.Unmarshal(challengeRaw, &challenge); err != nil || challenge.Type != "challenge" {
		t.Fatalf("unexpected challenge: %s", string(challengeRaw))
	}
	nonceBytes, err := base64.StdEncoding.DecodeString(challenge.Nonce)
	if err != nil {
		t.Fatal(err)
	}
	sigMsg := append([]byte(auth.RegisterDomainPrefix), nonceBytes...)
	sig := ed25519.Sign(priv, sigMsg)

	regPayload, _ := json.Marshal(map[string]string{
		"type":       "register",
		"public_key": base64.StdEncoding.EncodeToString(pub),
		"signature":  base64.StdEncoding.EncodeToString(sig),
		"host_name":  "Studio Mac",
		"auth_token": "secret-pan1c-token",
	})
	if err := hostCtrl.WriteMessage(ws.OpText, regPayload); err != nil {
		t.Fatal(err)
	}
	_, ackRaw, err := hostCtrl.ReadMessage()
	if err != nil {
		t.Fatal(err)
	}
	var ack struct {
		Type     string `json:"type"`
		DeviceID string `json:"device_id"`
	}
	if err := json.Unmarshal(ackRaw, &ack); err != nil || ack.Type != "registered" || ack.DeviceID != expectedID {
		t.Fatalf("unexpected register ack: %s", string(ackRaw))
	}

	// 2. Unauthorized client must be rejected with 401.
	badHeaders := http.Header{"Authorization": []string{"Bearer wrong-token"}}
	if _, err := ws.Dial(addr, "/v1/connect?target="+expectedID, badHeaders, 64*1024); err == nil {
		t.Fatal("expected 401 for wrong auth token")
	}

	// 3. Authorized client dials /v1/connect while host answers /v1/tunnel.
	clientDone := make(chan *ws.Conn, 1)
	go func() {
		headers := http.Header{"Authorization": []string{"Bearer secret-pan1c-token"}}
		c, err := ws.Dial(addr, "/v1/connect?target="+expectedID, headers, 16*1024*1024)
		if err != nil {
			t.Errorf("client dial failed: %v", err)
			return
		}
		clientDone <- c
	}()

	_, noticeRaw, err := hostCtrl.ReadMessage()
	if err != nil {
		t.Fatalf("host read incoming notice failed: %v", err)
	}
	var notice struct {
		Type         string `json:"type"`
		SessionToken string `json:"session_token"`
	}
	if err := json.Unmarshal(noticeRaw, &notice); err != nil || notice.Type != "incoming" || notice.SessionToken == "" {
		t.Fatalf("unexpected incoming notice: %s", string(noticeRaw))
	}

	hostTunnel, err := ws.Dial(addr, "/v1/tunnel?token="+notice.SessionToken, nil, 16*1024*1024)
	if err != nil {
		t.Fatalf("host dial /v1/tunnel failed: %v", err)
	}
	defer hostTunnel.Close()

	clientTunnel := <-clientDone
	defer clientTunnel.Close()

	// Both sides receive {"type":"ready"} before opaque binary E2EE begins.
	_, hostReady, err := hostTunnel.ReadMessage()
	if err != nil || !strings.Contains(string(hostReady), `"ready"`) {
		t.Fatalf("expected host ready, got %s (%v)", string(hostReady), err)
	}
	_, clientReady, err := clientTunnel.ReadMessage()
	if err != nil || !strings.Contains(string(clientReady), `"ready"`) {
		t.Fatalf("expected client ready, got %s (%v)", string(clientReady), err)
	}

	// 4. Exchange binary ciphertext frames in both directions.
	c2h := []byte("opaque-ciphertext-client-to-host-0123456789")
	if err := clientTunnel.WriteMessage(ws.OpBinary, c2h); err != nil {
		t.Fatal(err)
	}
	op, gotH, err := hostTunnel.ReadMessage()
	if err != nil || op != ws.OpBinary || string(gotH) != string(c2h) {
		t.Fatalf("host received wrong binary frame: op=%d data=%q err=%v", op, gotH, err)
	}

	h2c := make([]byte, 128*1024)
	_, _ = rand.Read(h2c)
	if err := hostTunnel.WriteMessage(ws.OpBinary, h2c); err != nil {
		t.Fatal(err)
	}
	op, gotC, err := clientTunnel.ReadMessage()
	if err != nil || op != ws.OpBinary || len(gotC) != len(h2c) {
		t.Fatalf("client received wrong large frame: op=%d len=%d err=%v", op, len(gotC), err)
	}
	for i := range h2c {
		if gotC[i] != h2c[i] {
			t.Fatalf("byte mismatch at offset %d", i)
		}
	}

	metrics := relay.Metrics()
	if metrics.TotalBytesRelayed < uint64(len(c2h)+len(h2c)) {
		t.Fatalf("expected byte accounting >= %d, got %d", len(c2h)+len(h2c), metrics.TotalBytesRelayed)
	}
}
