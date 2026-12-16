// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

package main

import (
	"context"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/swiftdesk/relay/internal/auth"
	"github.com/swiftdesk/relay/internal/server"
)

func main() {
	listenAddr := flag.String("listen", envOr("SWIFTDESK_RELAY_LISTEN", ":8443"), "Address to listen on (e.g. :8443 or 127.0.0.1:8080 behind Caddy/Nginx)")
	authToken := flag.String("auth-token", os.Getenv("SWIFTDESK_RELAY_TOKEN"), "Optional shared secret token; empty allows open registration")
	maxMbps := flag.Int("max-mbps", envIntOr("SWIFTDESK_RELAY_MAX_MBPS", 0), "Optional per-tunnel bandwidth cap in Mbps (0 = unlimited)")
	tlsCert := flag.String("tls-cert", os.Getenv("SWIFTDESK_RELAY_TLS_CERT"), "Optional TLS certificate PEM path (leave empty when behind Caddy/Nginx)")
	tlsKey := flag.String("tls-key", os.Getenv("SWIFTDESK_RELAY_TLS_KEY"), "Optional TLS private key PEM path")
	flag.Parse()

	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	quota := auth.Quota{}
	if *maxMbps > 0 {
		quota.MaxBytesPerSec = int64(*maxMbps) * 1_000_000 / 8
	}

	var authorizer auth.Authorizer
	if *authToken != "" {
		authorizer = auth.StaticTokenAuthorizer{
			ExpectedToken: *authToken,
			DefaultQuota:  quota,
		}
		logger.Info("relay authorization enabled (static shared token)")
	} else {
		authorizer = auth.OpenAuthorizer{DefaultQuota: quota}
		logger.Info("relay authorization open (no --auth-token set)")
	}

	relay := server.New(server.Config{
		Authorizer: authorizer,
		Logger:     logger,
	})

	httpServer := &http.Server{
		Addr:              *listenAddr,
		Handler:           relay.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		logger.Info("ScreenSwoop zero-knowledge relay listening", "addr", *listenAddr, "tls", *tlsCert != "")
		var err error
		if *tlsCert != "" && *tlsKey != "" {
			err = httpServer.ListenAndServeTLS(*tlsCert, *tlsKey)
		} else {
			err = httpServer.ListenAndServe()
		}
		if err != nil && err != http.ErrServerClosed {
			logger.Error("server exited", "err", err)
			os.Exit(1)
		}
	}()

	<-ctx.Done()
	logger.Info("shutting down relay gracefully")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(shutdownCtx)
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func envIntOr(key string, fallback int) int {
	if v := os.Getenv(key); v != "" {
		if parsed, err := strconv.Atoi(v); err == nil {
			return parsed
		}
	}
	return fallback
}
