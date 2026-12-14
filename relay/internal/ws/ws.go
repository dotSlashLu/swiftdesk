// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

// Package ws implements a minimal, zero-dependency RFC 6455 WebSocket server and
// client focused on low-latency binary framing and zero-allocation hot paths.
package ws

import (
	"bufio"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	OpContinuation byte = 0x0
	OpText         byte = 0x1
	OpBinary       byte = 0x2
	OpClose        byte = 0x8
	OpPing         byte = 0x9
	OpPong         byte = 0xA

	wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
)

var (
	ErrMessageTooLarge = errors.New("websocket message exceeds configured limit")
	ErrProtocol        = errors.New("websocket protocol violation")
)

// Conn represents an upgraded RFC 6455 WebSocket connection.
type Conn struct {
	netConn     net.Conn
	br          *bufio.Reader
	bw          *bufio.Writer
	isClient    bool
	maxMsgLen   int64
	readTimeout time.Duration

	writeMu sync.Mutex
	closed  bool
}

// Upgrade upgrades an incoming HTTP/1.1 request to a WebSocket connection.
func Upgrade(w http.ResponseWriter, r *http.Request, maxMessageBytes int64) (*Conn, error) {
	if !headerContainsToken(r.Header, "Connection", "upgrade") ||
		!strings.EqualFold(strings.TrimSpace(r.Header.Get("Upgrade")), "websocket") {
		http.Error(w, "Expected WebSocket upgrade", http.StatusBadRequest)
		return nil, fmt.Errorf("%w: missing upgrade headers", ErrProtocol)
	}
	key := strings.TrimSpace(r.Header.Get("Sec-WebSocket-Key"))
	if key == "" {
		http.Error(w, "Missing Sec-WebSocket-Key", http.StatusBadRequest)
		return nil, fmt.Errorf("%w: missing key", ErrProtocol)
	}

	hijacker, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "WebSocket hijacking unsupported", http.StatusInternalServerError)
		return nil, errors.New("http.ResponseWriter does not implement http.Hijacker")
	}
	netConn, rw, err := hijacker.Hijack()
	if err != nil {
		return nil, err
	}

	if tcp, ok := netConn.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
	}

	accept := computeAcceptKey(key)
	resp := "HTTP/1.1 101 Switching Protocols\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Accept: " + accept + "\r\n\r\n"
	if _, err := rw.WriteString(resp); err != nil {
		_ = netConn.Close()
		return nil, err
	}
	if err := rw.Flush(); err != nil {
		_ = netConn.Close()
		return nil, err
	}

	return &Conn{
		netConn:   netConn,
		br:        bufio.NewReaderSize(rw.Reader, 64*1024),
		bw:        bufio.NewWriterSize(netConn, 64*1024),
		isClient:  false,
		maxMsgLen: maxMessageBytes,
	}, nil
}

// Dial connects as an RFC 6455 client (used in automated integration tests).
func Dial(rawHostPort, path string, headers http.Header, maxMessageBytes int64) (*Conn, error) {
	netConn, err := net.DialTimeout("tcp", rawHostPort, 5*time.Second)
	if err != nil {
		return nil, err
	}
	if tcp, ok := netConn.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
	}

	var nonce [16]byte
	if _, err := io.ReadFull(rand.Reader, nonce[:]); err != nil {
		_ = netConn.Close()
		return nil, err
	}
	key := base64.StdEncoding.EncodeToString(nonce[:])

	var sb strings.Builder
	fmt.Fprintf(&sb, "GET %s HTTP/1.1\r\n", path)
	fmt.Fprintf(&sb, "Host: %s\r\n", rawHostPort)
	sb.WriteString("Upgrade: websocket\r\n")
	sb.WriteString("Connection: Upgrade\r\n")
	fmt.Fprintf(&sb, "Sec-WebSocket-Key: %s\r\n", key)
	sb.WriteString("Sec-WebSocket-Version: 13\r\n")
	for k, vals := range headers {
		for _, v := range vals {
			fmt.Fprintf(&sb, "%s: %s\r\n", k, v)
		}
	}
	sb.WriteString("\r\n")

	if _, err := io.WriteString(netConn, sb.String()); err != nil {
		_ = netConn.Close()
		return nil, err
	}

	br := bufio.NewReaderSize(netConn, 64*1024)
	resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodGet})
	if err != nil {
		_ = netConn.Close()
		return nil, err
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		_ = resp.Body.Close()
		_ = netConn.Close()
		return nil, fmt.Errorf("unexpected status %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	if resp.Header.Get("Sec-WebSocket-Accept") != computeAcceptKey(key) {
		_ = netConn.Close()
		return nil, fmt.Errorf("%w: invalid Sec-WebSocket-Accept", ErrProtocol)
	}

	return &Conn{
		netConn:   netConn,
		br:        br,
		bw:        bufio.NewWriterSize(netConn, 64*1024),
		isClient:  true,
		maxMsgLen: maxMessageBytes,
	}, nil
}

func (c *Conn) SetReadDeadline(t time.Time) error {
	return c.netConn.SetReadDeadline(t)
}

// SetReadTimeout automatically refreshes the underlying read deadline whenever any
// frame (including Pong/Ping keepalives) arrives.
func (c *Conn) SetReadTimeout(d time.Duration) {
	c.readTimeout = d
	if d > 0 {
		_ = c.netConn.SetReadDeadline(time.Now().Add(d))
	} else {
		_ = c.netConn.SetReadDeadline(time.Time{})
	}
}

func (c *Conn) SetWriteDeadline(t time.Time) error {
	return c.netConn.SetWriteDeadline(t)
}

func (c *Conn) RemoteAddr() net.Addr {
	return c.netConn.RemoteAddr()
}

// ReadMessage reads a complete (possibly fragmented) text or binary message.
// Control frames (ping/pong/close) are handled transparently.
func (c *Conn) ReadMessage() (byte, []byte, error) {
	var msgOp byte
	var assembled []byte

	for {
		fin, op, payload, err := c.readFrame()
		if err != nil {
			return 0, nil, err
		}

		switch op {
		case OpPing:
			if c.readTimeout > 0 {
				_ = c.netConn.SetReadDeadline(time.Now().Add(c.readTimeout))
			}
			_ = c.WriteControl(OpPong, payload)
			continue
		case OpPong:
			if c.readTimeout > 0 {
				_ = c.netConn.SetReadDeadline(time.Now().Add(c.readTimeout))
			}
			continue
		case OpClose:
			_ = c.WriteControl(OpClose, nil)
			return 0, nil, io.EOF
		case OpText, OpBinary:
			if msgOp != 0 {
				return 0, nil, fmt.Errorf("%w: interleaved data frame", ErrProtocol)
			}
			msgOp = op
			if fin {
				return msgOp, payload, nil
			}
			assembled = append(assembled, payload...)
		case OpContinuation:
			if msgOp == 0 {
				return 0, nil, fmt.Errorf("%w: unexpected continuation frame", ErrProtocol)
			}
			if int64(len(assembled))+int64(len(payload)) > c.maxMsgLen {
				return 0, nil, ErrMessageTooLarge
			}
			assembled = append(assembled, payload...)
			if fin {
				return msgOp, assembled, nil
			}
		default:
			return 0, nil, fmt.Errorf("%w: unsupported opcode 0x%x", ErrProtocol, op)
		}
	}
}

func (c *Conn) readFrame() (bool, byte, []byte, error) {
	var hdr [2]byte
	if _, err := io.ReadFull(c.br, hdr[:]); err != nil {
		return false, 0, nil, err
	}
	fin := (hdr[0] & 0x80) != 0
	op := hdr[0] & 0x0F
	masked := (hdr[1] & 0x80) != 0
	length := uint64(hdr[1] & 0x7F)

	switch length {
	case 126:
		var ext [2]byte
		if _, err := io.ReadFull(c.br, ext[:]); err != nil {
			return false, 0, nil, err
		}
		length = uint64(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		if _, err := io.ReadFull(c.br, ext[:]); err != nil {
			return false, 0, nil, err
		}
		length = binary.BigEndian.Uint64(ext[:])
	}

	if op >= 0x8 && length > 125 {
		return false, 0, nil, fmt.Errorf("%w: control frame > 125 bytes", ErrProtocol)
	}
	if int64(length) > c.maxMsgLen {
		return false, 0, nil, ErrMessageTooLarge
	}

	var maskKey [4]byte
	if masked {
		if _, err := io.ReadFull(c.br, maskKey[:]); err != nil {
			return false, 0, nil, err
		}
	}

	payload := make([]byte, length)
	if length > 0 {
		if _, err := io.ReadFull(c.br, payload); err != nil {
			return false, 0, nil, err
		}
		if masked {
			applyMask(payload, maskKey)
		}
	}
	return fin, op, payload, nil
}

// WriteMessage writes a single FIN data frame (OpText or OpBinary).
func (c *Conn) WriteMessage(op byte, payload []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed {
		return net.ErrClosed
	}
	return c.writeFrameLocked(op, payload)
}

// WriteControl writes a WebSocket control frame (OpPing, OpPong, or OpClose).
func (c *Conn) WriteControl(op byte, payload []byte) error {
	if len(payload) > 125 {
		payload = payload[:125]
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed {
		return net.ErrClosed
	}
	return c.writeFrameLocked(op, payload)
}

func (c *Conn) writeFrameLocked(op byte, payload []byte) error {
	var hdr [14]byte
	hdr[0] = 0x80 | (op & 0x0F)
	n := 2
	maskBit := byte(0)
	if c.isClient {
		maskBit = 0x80
	}

	l := len(payload)
	switch {
	case l <= 125:
		hdr[1] = maskBit | byte(l)
	case l <= 65535:
		hdr[1] = maskBit | 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(l))
		n = 4
	default:
		hdr[1] = maskBit | 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(l))
		n = 10
	}

	if c.isClient {
		var maskKey [4]byte
		_, _ = io.ReadFull(rand.Reader, maskKey[:])
		copy(hdr[n:n+4], maskKey[:])
		n += 4
		if _, err := c.bw.Write(hdr[:n]); err != nil {
			return err
		}
		if l > 0 {
			masked := make([]byte, l)
			copy(masked, payload)
			applyMask(masked, maskKey)
			if _, err := c.bw.Write(masked); err != nil {
				return err
			}
		}
		return c.bw.Flush()
	}

	if _, err := c.bw.Write(hdr[:n]); err != nil {
		return err
	}
	if l > 0 {
		if _, err := c.bw.Write(payload); err != nil {
			return err
		}
	}
	return c.bw.Flush()
}

func (c *Conn) Close() error {
	c.writeMu.Lock()
	if c.closed {
		c.writeMu.Unlock()
		return nil
	}
	c.closed = true
	_ = c.writeFrameLocked(OpClose, nil)
	c.writeMu.Unlock()
	return c.netConn.Close()
}

func applyMask(buf []byte, key [4]byte) {
	// Fast word-wise XOR for large video frames.
	n := len(buf)
	i := 0
	if n >= 8 {
		var key8 [8]byte
		copy(key8[0:4], key[:])
		copy(key8[4:8], key[:])
		k64 := binary.LittleEndian.Uint64(key8[:])
		for ; i+8 <= n; i += 8 {
			v := binary.LittleEndian.Uint64(buf[i : i+8])
			binary.LittleEndian.PutUint64(buf[i:i+8], v^k64)
		}
	}
	for ; i < n; i++ {
		buf[i] ^= key[i&3]
	}
}

func computeAcceptKey(key string) string {
	h := sha1.New()
	_, _ = io.WriteString(h, key+wsGUID)
	return base64.StdEncoding.EncodeToString(h.Sum(nil))
}

func headerContainsToken(h http.Header, name, token string) bool {
	for _, val := range h.Values(name) {
		for _, part := range strings.Split(val, ",") {
			if strings.EqualFold(strings.TrimSpace(part), token) {
				return true
			}
		}
	}
	return false
}
