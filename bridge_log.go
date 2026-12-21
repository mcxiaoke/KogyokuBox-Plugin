package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const bridgeLogMaxBytes = 512 << 10

var bridgeLogMu sync.Mutex

// bridgeLogPath 返回与游戏宿主共用的 runtime/logs/petbridge.log，
// 方便用户在小玉插件页点击「日志目录」或「导出日志」一并拿到完整链路日志。
func bridgeLogPath() string {
	if exe, err := os.Executable(); err == nil && exe != "" {
		dir := filepath.Dir(exe)
		if info, statErr := os.Stat(filepath.Join(dir, "runtime")); statErr == nil && info.IsDir() {
			return filepath.Join(dir, "runtime", "logs", "petbridge.log")
		}
	}
	if root := os.Getenv("LOCALAPPDATA"); root != "" {
		return filepath.Join(root, "KogyokuBox", "plugins", "pets", "live", "runtime", "logs", "petbridge.log")
	}
	return ""
}

func appendBridgeLogAt(path, component, msg string) {
	if path == "" || strings.TrimSpace(msg) == "" {
		return
	}
	bridgeLogMu.Lock()
	defer bridgeLogMu.Unlock()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return
	}
	if info, err := os.Stat(path); err == nil && info.Size() >= bridgeLogMaxBytes {
		backup := path + ".1"
		_ = os.Remove(backup)
		_ = os.Rename(path, backup)
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		return
	}
	defer file.Close()
	line := fmt.Sprintf("%s [%s] %s\n", time.Now().Format("2006-01-02 15:04:05.000"), component, strings.ReplaceAll(strings.TrimSpace(msg), "\n", " "))
	_, _ = file.WriteString(line)
}

func writeBridgeLog(component, format string, args ...any) {
	// 单测期间不往本机真实运行目录写日志。
	if flag.Lookup("test.v") != nil {
		return
	}
	appendBridgeLogAt(bridgeLogPath(), component, fmt.Sprintf(format, args...))
}
