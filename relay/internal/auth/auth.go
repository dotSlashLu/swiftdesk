// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

// Package auth provides cryptographic Ed25519 device-ID verification and an
// extensible Authorizer hook for self-hosted tokens or future managed bandwidth plans.
package auth

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"fmt"
	"strings"
	"time"
)

const RegisterDomainPrefix = "SwiftDesk-RelayReg-v1"

var (
	ErrUnauthorized     = errors.New("unauthorized relay token")
	ErrInvalidPublicKey = errors.New("invalid Ed25519 public key")
	ErrInvalidSignature = errors.New("invalid Ed25519 registration signature")
)

// Role indicates whether an authorization request is for registering a host or opening a client session.
type Role string

const (
	RoleHost   Role = "host"
	RoleClient Role = "client"
)

// Request carries metadata available when authorizing a relay registration or tunnel connection.
type Request struct {
	Role           Role
	DeviceID       string
	TargetDeviceID string
	Token          string
	RemoteAddr     string
}

// Quota specifies optional per-session limits returned by an Authorizer.
// Zero values mean unlimited.
type Quota struct {
	MaxBytesPerSec int64
	MaxSessionTTL  time.Duration
}

// Authorizer is the single pluggable policy seam shared by self-hosted relays
// and future managed/commercial SwiftDesk Cloud Relay deployments.
type Authorizer interface {
	Authorize(ctx context.Context, req Request) (Quota, error)
}

// OpenAuthorizer permits all peers with an optional global bandwidth cap.
type OpenAuthorizer struct {
	DefaultQuota Quota
}

func (a OpenAuthorizer) Authorize(_ context.Context, _ Request) (Quota, error) {
	return a.DefaultQuota, nil
}

// StaticTokenAuthorizer requires a shared secret token (constant-time compared)
// for private self-hosted deployments (e.g., a personal VPS).
type StaticTokenAuthorizer struct {
	ExpectedToken string
	DefaultQuota  Quota
}

func (a StaticTokenAuthorizer) Authorize(_ context.Context, req Request) (Quota, error) {
	if subtle.ConstantTimeCompare([]byte(req.Token), []byte(a.ExpectedToken)) != 1 {
		return Quota{}, ErrUnauthorized
	}
	return a.DefaultQuota, nil
}

// DeriveDeviceID derives the canonical XXXX-XXXX-XXXX-XXXX DeviceID from a 32-byte Ed25519 public key.
// Matches SwiftDeskKit's `DeviceIdentity.deriveDeviceID(from:)` byte-for-byte.
func DeriveDeviceID(publicKey []byte) (string, error) {
	if len(publicKey) != ed25519.PublicKeySize {
		return "", ErrInvalidPublicKey
	}
	sum := sha256.Sum256(publicKey)
	return fmt.Sprintf("%02X%02X-%02X%02X-%02X%02X-%02X%02X",
		sum[0], sum[1], sum[2], sum[3], sum[4], sum[5], sum[6], sum[7]), nil
}

// NormalizeDeviceID canonicalizes user-entered IDs (case-insensitive, accepts with or without dashes).
func NormalizeDeviceID(raw string) string {
	cleaned := strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(raw), "-", ""))
	if len(cleaned) == 16 {
		return cleaned[0:4] + "-" + cleaned[4:8] + "-" + cleaned[8:12] + "-" + cleaned[12:16]
	}
	return strings.ToUpper(strings.TrimSpace(raw))
}

// VerifyRegistrationSignature proves the registering host holds the Ed25519 private key for its DeviceID.
func VerifyRegistrationSignature(publicKey, nonce, signature []byte) (string, error) {
	if len(publicKey) != ed25519.PublicKeySize {
		return "", ErrInvalidPublicKey
	}
	if len(signature) != ed25519.SignatureSize {
		return "", ErrInvalidSignature
	}
	msg := make([]byte, 0, len(RegisterDomainPrefix)+len(nonce))
	msg = append(msg, RegisterDomainPrefix...)
	msg = append(msg, nonce...)
	if !ed25519.Verify(ed25519.PublicKey(publicKey), msg, signature) {
		return "", ErrInvalidSignature
	}
	return DeriveDeviceID(publicKey)
}
