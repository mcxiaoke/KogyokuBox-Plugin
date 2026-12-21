package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAppendBridgeLogRotatesAtLimit(t *testing.T) {
	logPath := filepath.Join(t.TempDir(), "logs", "petbridge.log")
	appendBridgeLogAt(logPath, "bridge", "BRIDGE_STARTED port=12345")
	raw, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), "[bridge] BRIDGE_STARTED port=12345") {
		t.Fatalf("unexpected log content: %q", string(raw))
	}

	// 写入超过上限的旧内容后，再追加一条应自动轮转到 .1。
	if err := os.WriteFile(logPath, make([]byte, bridgeLogMaxBytes), 0600); err != nil {
		t.Fatal(err)
	}
	appendBridgeLogAt(logPath, "client", "READ_FAILED scope=full err=timeout")
	if _, err := os.Stat(logPath + ".1"); err != nil {
		t.Fatalf("expected rotated backup log: %v", err)
	}
	rotated, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(rotated), "[client] READ_FAILED scope=full err=timeout") || len(rotated) >= bridgeLogMaxBytes {
		t.Fatalf("expected fresh rotated log, got len=%d content=%q", len(rotated), string(rotated))
	}
}
