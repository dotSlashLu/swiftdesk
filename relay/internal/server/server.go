// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

// Package server implements the SwiftDesk zero-knowledge relay hub.
//
// The relay NEVER inspects, decrypts, or holds session keys:
//   - Hosts prove ownership of their Ed25519 DeviceID on /v1/register.
//   - Clients request a tunnel to a target DeviceID on /v1/connect.
//   - The relay issues a one-time random session token, signals the host over its
//     control socket, and splices the two binary WebSocket streams on /v1/tunnel.
//   - All session traffic inside the spliced tunnel is E2EE (X25519 + ChaCha20-Poly1305
//     + Ed25519 channel-bound AuthHandshake) between the two Apple devices.
package server

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/swiftdesk/relay/internal/auth"
	"github.com/swiftdesk/relay/internal/ws"
)

const (
	maxControlMsgBytes = 64 * 1024
	maxTunnelMsgBytes  = 16 * 1024 * 1024
	pingInterval       = 25 * time.Second
	hostReadTimeout    = 75 * time.Second
	pairTimeout        = 15 * time.Second
	authReadTimeout    = 10 * time.Second
)

type Config struct {
	Authorizer auth.Authorizer
	Logger     *slog.Logger
}

type MetricsSnapshot struct {
	UptimeSeconds      int64  `json:"uptime_seconds"`
	OnlineHosts        int64  `json:"online_hosts"`
	ActiveTunnels      int64  `json:"active_tunnels"`
	TotalTunnels       uint64 `json:"total_tunnels"`
	TotalBytesRelayed  uint64 `json:"total_bytes_relayed"`
	AuthFailures       uint64 `json:"auth_failures"`
}

type registeredHost struct {
	deviceID string
	hostName string
	conn     *ws.Conn
	quota    auth.Quota
}

type pendingPair struct {
	token       string
	hostID      string
	clientConn  *ws.Conn
	quota       auth.Quota
	hostArrived chan *ws.Conn
}

type RelayServer struct {
	cfg       Config
	logger    *slog.Logger
	startedAt time.Time

	mu      sync.RWMutex
	hosts   map[string]*registeredHost
	pending map[string]*pendingPair

	onlineHosts       atomic.Int64
	activeTunnels     atomic.Int64
	totalTunnels      atomic.Uint64
	totalBytesRelayed atomic.Uint64
	authFailures      atomic.Uint64
}

func New(cfg Config) *RelayServer {
	if cfg.Authorizer == nil {
		cfg.Authorizer = auth.OpenAuthorizer{}
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}
	return &RelayServer{
		cfg:       cfg,
		logger:    logger,
		startedAt: time.Now(),
		hosts:     make(map[string]*registeredHost),
		pending:   make(map[string]*pendingPair),
	}
}

func (s *RelayServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", s.handleHealthz)
	mux.HandleFunc("/metrics", s.handleMetrics)
	mux.HandleFunc("/v1/register", s.handleRegister)
	mux.HandleFunc("/v1/connect", s.handleConnect)
	mux.HandleFunc("/v1/tunnel", s.handleHostTunnel)
	return mux
}

func (s *RelayServer) Metrics() MetricsSnapshot {
	return MetricsSnapshot{
		UptimeSeconds:     int64(time.Since(s.startedAt).Seconds()),
		OnlineHosts:       s.onlineHosts.Load(),
		ActiveTunnels:     s.activeTunnels.Load(),
		TotalTunnels:      s.totalTunnels.Load(),
		TotalBytesRelayed: s.totalBytesRelayed.Load(),
		AuthFailures:      s.authFailures.Load(),
	}
}

func (s *RelayServer) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"status":       "ok",
		"online_hosts": s.onlineHosts.Load(),
	})
}

func (s *RelayServer) handleMetrics(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(s.Metrics())
}

// MARK: - Host Control Registration (/v1/register)

type challengeMsg struct {
	Type  string `json:"type"`
	Nonce string `json:"nonce"`
}

type registerRequest struct {
	Type      string `json:"type"`
	PublicKey string `json:"public_key"`
	Signature string `json:"signature"`
	HostName  string `json:"host_name"`
	AuthToken string `json:"auth_token"`
}

type registerAck struct {
	Type     string `json:"type"`
	DeviceID string `json:"device_id,omitempty"`
	Error    string `json:"error,omitempty"`
}

type incomingSessionNotice struct {
	Type         string `json:"type"`
	SessionToken string `json:"session_token"`
	ClientAddr   string `json:"client_addr,omitempty"`
}

func (s *RelayServer) handleRegister(w http.ResponseWriter, r *http.Request) {
	conn, err := ws.Upgrade(w, r, maxControlMsgBytes)
	if err != nil {
		return
	}
	defer conn.Close()

	// Step 1: Issue fresh 32-byte Ed25519 proof-of-possession challenge.
	var nonce [32]byte
	if _, err := io.ReadFull(rand.Reader, nonce[:]); err != nil {
		return
	}
	_ = conn.SetWriteDeadline(time.Now().Add(authReadTimeout))
	if err := writeJSON(conn, challengeMsg{
		Type:  "challenge",
		Nonce: base64.StdEncoding.EncodeToString(nonce[:]),
	}); err != nil {
		return
	}

	// Step 2: Receive signed registration.
	_ = conn.SetReadDeadline(time.Now().Add(authReadTimeout))
	_, raw, err := conn.ReadMessage()
	if err != nil {
		return
	}
	var req registerRequest
	if err := json.Unmarshal(raw, &req); err != nil || req.Type != "register" {
		_ = writeJSON(conn, registerAck{Type: "error", Error: "invalid register payload"})
		return
	}

	pubBytes, err := base64.StdEncoding.DecodeString(req.PublicKey)
	if err != nil {
		s.authFailures.Add(1)
		_ = writeJSON(conn, registerAck{Type: "error", Error: "invalid public_key base64"})
		return
	}
	sigBytes, err := base64.StdEncoding.DecodeString(req.Signature)
	if err != nil {
		s.authFailures.Add(1)
		_ = writeJSON(conn, registerAck{Type: "error", Error: "invalid signature base64"})
		return
	}

	deviceID, err := auth.VerifyRegistrationSignature(pubBytes, nonce[:], sigBytes)
	if err != nil {
		s.authFailures.Add(1)
		_ = writeJSON(conn, registerAck{Type: "error", Error: err.Error()})
		return
	}

	token := req.AuthToken
	if token == "" {
		token = extractBearerOrQueryToken(r)
	}
	quota, err := s.cfg.Authorizer.Authorize(r.Context(), auth.Request{
		Role:       auth.RoleHost,
		DeviceID:   deviceID,
		Token:      token,
		RemoteAddr: r.RemoteAddr,
	})
	if err != nil {
		s.authFailures.Add(1)
		_ = writeJSON(conn, registerAck{Type: "error", Error: err.Error()})
		return
	}

	host := &registeredHost{
		deviceID: deviceID,
		hostName: req.HostName,
		conn:     conn,
		quota:    quota,
	}

	s.mu.Lock()
	if prev, exists := s.hosts[deviceID]; exists {
		_ = prev.conn.Close()
	} else {
		s.onlineHosts.Add(1)
	}
	s.hosts[deviceID] = host
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		if cur, ok := s.hosts[deviceID]; ok && cur == host {
			delete(s.hosts, deviceID)
			s.onlineHosts.Add(-1)
		}
		s.mu.Unlock()
		s.logger.Info("host disconnected", "device_id", deviceID)
	}()

	_ = conn.SetWriteDeadline(time.Now().Add(authReadTimeout))
	if err := writeJSON(conn, registerAck{Type: "registered", DeviceID: deviceID}); err != nil {
		return
	}
	_ = conn.SetWriteDeadline(time.Time{})
	s.logger.Info("host registered", "device_id", deviceID, "name", req.HostName, "remote", r.RemoteAddr)

	// Keepalive pinger + reader loop.
	done := make(chan struct{})
	defer close(done)
	go func() {
		ticker := time.NewTicker(pingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
				if err := conn.WriteControl(ws.OpPing, nil); err != nil {
					_ = conn.Close()
					return
				}
				_ = conn.SetWriteDeadline(time.Time{})
			}
		}
	}()

	conn.SetReadTimeout(hostReadTimeout)
	for {
		if _, _, err := conn.ReadMessage(); err != nil {
			return
		}
		conn.SetReadTimeout(hostReadTimeout)
	}
}

// MARK: - Client Tunnel Request (/v1/connect) & Host Tunnel Pairing (/v1/tunnel)

type tunnelReadyMsg struct {
	Type  string `json:"type"`
	Error string `json:"error,omitempty"`
}

func (s *RelayServer) handleConnect(w http.ResponseWriter, r *http.Request) {
	targetID := auth.NormalizeDeviceID(r.URL.Query().Get("target"))
	if targetID == "" {
		http.Error(w, "missing target device ID", http.StatusBadRequest)
		return
	}
	token := extractBearerOrQueryToken(r)
	quota, err := s.cfg.Authorizer.Authorize(r.Context(), auth.Request{
		Role:           auth.RoleClient,
		TargetDeviceID: targetID,
		Token:          token,
		RemoteAddr:     r.RemoteAddr,
	})
	if err != nil {
		s.authFailures.Add(1)
		http.Error(w, err.Error(), http.StatusUnauthorized)
		return
	}

	s.mu.RLock()
	host, online := s.hosts[targetID]
	s.mu.RUnlock()
	if !online {
		http.Error(w, "target host is offline", http.StatusNotFound)
		return
	}

	clientConn, err := ws.Upgrade(w, r, maxTunnelMsgBytes)
	if err != nil {
		return
	}
	defer clientConn.Close()

	sessionToken := randomHexToken(32)
	pair := &pendingPair{
		token:       sessionToken,
		hostID:      targetID,
		clientConn:  clientConn,
		quota:       mergeQuota(quota, host.quota),
		hostArrived: make(chan *ws.Conn, 1),
	}

	s.mu.Lock()
	s.pending[sessionToken] = pair
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		delete(s.pending, sessionToken)
		s.mu.Unlock()
	}()

	// Signal the target host over its persistent control socket to open /v1/tunnel.
	_ = host.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	err = writeJSON(host.conn, incomingSessionNotice{
		Type:         "incoming",
		SessionToken: sessionToken,
	})
	_ = host.conn.SetWriteDeadline(time.Time{})
	if err != nil {
		_ = writeJSON(clientConn, tunnelReadyMsg{Type: "error", Error: "host control link lost"})
		return
	}

	timer := time.NewTimer(pairTimeout)
	defer timer.Stop()

	var hostConn *ws.Conn
	select {
	case hostConn = <-pair.hostArrived:
	case <-timer.C:
		_ = writeJSON(clientConn, tunnelReadyMsg{Type: "error", Error: "timed out waiting for host"})
		return
	case <-r.Context().Done():
		return
	}
	defer hostConn.Close()

	// Notify both ends that the zero-knowledge binary tunnel is spliced and ready.
	if err := writeJSON(clientConn, tunnelReadyMsg{Type: "ready"}); err != nil {
		return
	}
	if err := writeJSON(hostConn, tunnelReadyMsg{Type: "ready"}); err != nil {
		return
	}

	s.spliceBidirectional(r.Context(), targetID, clientConn, hostConn, pair.quota)
}

func (s *RelayServer) handleHostTunnel(w http.ResponseWriter, r *http.Request) {
	sessionToken := r.URL.Query().Get("token")
	if sessionToken == "" {
		http.Error(w, "missing session token", http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	pair, ok := s.pending[sessionToken]
	if ok {
		delete(s.pending, sessionToken)
	}
	s.mu.Unlock()

	if !ok {
		http.Error(w, "unknown or expired session token", http.StatusNotFound)
		return
	}

	hostConn, err := ws.Upgrade(w, r, maxTunnelMsgBytes)
	if err != nil {
		return
	}

	select {
	case pair.hostArrived <- hostConn:
		// Ownership of hostConn transferred to handleConnect's splice lifecycle.
	default:
		_ = hostConn.Close()
	}
}

// spliceBidirectional forwards opaque encrypted binary WebSocket frames in both directions.
func (s *RelayServer) spliceBidirectional(ctx context.Context, hostID string, clientConn, hostConn *ws.Conn, quota auth.Quota) {
	s.activeTunnels.Add(1)
	s.totalTunnels.Add(1)
	defer s.activeTunnels.Add(-1)

	if quota.MaxSessionTTL > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, quota.MaxSessionTTL)
		defer cancel()
	}

	s.logger.Info("tunnel spliced", "host_id", hostID)
	defer s.logger.Info("tunnel closed", "host_id", hostID)

	var limiter *rateLimiter
	if quota.MaxBytesPerSec > 0 {
		limiter = newRateLimiter(quota.MaxBytesPerSec)
	}

	var wg sync.WaitGroup
	wg.Add(2)

	pipe := func(src, dst *ws.Conn) {
		defer wg.Done()
		for {
			op, msg, err := src.ReadMessage()
			if err != nil {
				_ = dst.Close()
				return
			}
			if limiter != nil {
				if err := limiter.Wait(ctx, int64(len(msg))); err != nil {
					_ = dst.Close()
					return
				}
			}
			if err := dst.WriteMessage(op, msg); err != nil {
				_ = src.Close()
				return
			}
			s.totalBytesRelayed.Add(uint64(len(msg)))
		}
	}

	go pipe(clientConn, hostConn)
	go pipe(hostConn, clientConn)

	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()

	select {
	case <-done:
	case <-ctx.Done():
		_ = clientConn.Close()
		_ = hostConn.Close()
		<-done
	}
}

// MARK: - Helpers

func writeJSON(conn *ws.Conn, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return conn.WriteMessage(ws.OpText, b)
}

func randomHexToken(numBytes int) string {
	b := make([]byte, numBytes)
	_, _ = io.ReadFull(rand.Reader, b)
	return hex.EncodeToString(b)
}

func extractBearerOrQueryToken(r *http.Request) string {
	if h := r.Header.Get("Authorization"); len(h) > 7 && (h[:7] == "Bearer " || h[:7] == "bearer ") {
		return h[7:]
	}
	return r.URL.Query().Get("auth_token")
}

func mergeQuota(a, b auth.Quota) auth.Quota {
	out := a
	if b.MaxBytesPerSec > 0 && (out.MaxBytesPerSec == 0 || b.MaxBytesPerSec < out.MaxBytesPerSec) {
		out.MaxBytesPerSec = b.MaxBytesPerSec
	}
	if b.MaxSessionTTL > 0 && (out.MaxSessionTTL == 0 || b.MaxSessionTTL < out.MaxSessionTTL) {
		out.MaxSessionTTL = b.MaxSessionTTL
	}
	return out
}

// Minimal token-bucket rate limiter (zero external dependencies).
type rateLimiter struct {
	mu           sync.Mutex
	bytesPerSec  float64
	burst        float64
	tokens       float64
	lastRefilled time.Time
}

func newRateLimiter(bytesPerSec int64) *rateLimiter {
	burst := float64(bytesPerSec)
	if burst < 512*1024 {
		burst = 512 * 1024
	}
	return &rateLimiter{
		bytesPerSec:  float64(bytesPerSec),
		burst:        burst,
		tokens:       burst,
		lastRefilled: time.Now(),
	}
}

func (l *rateLimiter) Wait(ctx context.Context, n int64) error {
	// A large keyframe may exceed the bucket capacity. Charge in increments
	// while forwarding the encrypted WebSocket message intact.
	remaining := float64(n)
	for {
		l.mu.Lock()
		now := time.Now()
		elapsed := now.Sub(l.lastRefilled).Seconds()
		l.lastRefilled = now
		l.tokens += elapsed * l.bytesPerSec
		if l.tokens > l.burst {
			l.tokens = l.burst
		}
		paid := min(l.tokens, remaining)
		l.tokens -= paid
		remaining -= paid
		if remaining <= 0 {
			l.mu.Unlock()
			return nil
		}
		deficit := min(l.burst, remaining)
		waitDur := time.Duration(deficit / l.bytesPerSec * float64(time.Second))
		if waitDur < time.Millisecond {
			waitDur = time.Millisecond
		}
		l.mu.Unlock()

		timer := time.NewTimer(waitDur)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

var _ = errors.New
