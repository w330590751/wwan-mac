//go:build darwin

package ims

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"sync"
)

type darwinIPSecInstaller struct {
	setkeyCommand string
}

func defaultIPSecInstaller() IPSecSAInstaller {
	return darwinIPSecInstaller{setkeyCommand: "/usr/sbin/setkey"}
}

type darwinIPSecHandle struct {
	mu            sync.Mutex
	setkeyCommand string
	config        IPSecSAConfig
	u1            uint32
	u2            uint32
	closed        bool
}

func (installer darwinIPSecInstaller) Install(ctx context.Context, config IPSecSAConfig) (IPSecSAHandle, error) {
	if err := validateIPSecSAConfig(config); err != nil {
		return nil, err
	}
	cmdPath := installer.setkeyCommand
	if cmdPath == "" {
		cmdPath = "/usr/sbin/setkey"
	}
	if _, err := exec.LookPath(cmdPath); err != nil {
		return nil, errors.New("ims: /usr/sbin/setkey is required for ipsec-3gpp on macOS")
	}

	// KAME setkey unique reqid fits in uint16 (1..16383)
	u1 := uint32((config.UEClientSPI^config.PCSCFServerSPI)%10000) + 1000
	u2 := uint32((config.UEServerSPI^config.PCSCFClientSPI)%10000) + 1000
	if u2 == u1 {
		u2 = u1 + 1
	}

	handle := &darwinIPSecHandle{
		setkeyCommand: cmdPath,
		config:        cloneIPSecSAConfig(config),
		u1:            u1,
		u2:            u2,
	}

	script, err := buildDarwinSetkeyInstall(config, u1, u2)
	if err != nil {
		zeroBytes(handle.config.EncryptionKey)
		zeroBytes(handle.config.IntegrityKey)
		return nil, err
	}
	// Best-effort clear stale policies/SAs for the exact same endpoints first
	_ = handle.cleanup(context.Background())

	if err := runSetkey(ctx, cmdPath, script); err != nil {
		_ = handle.cleanup(context.Background())
		zeroBytes(handle.config.EncryptionKey)
		zeroBytes(handle.config.IntegrityKey)
		return nil, fmt.Errorf("%w: %v", ErrIPSecInstall, err)
	}

	zeroBytes(handle.config.EncryptionKey)
	zeroBytes(handle.config.IntegrityKey)
	return handle, nil
}

func (handle *darwinIPSecHandle) Close(ctx context.Context) error {
	handle.mu.Lock()
	defer handle.mu.Unlock()
	if handle.closed {
		return nil
	}
	handle.closed = true
	return handle.cleanup(ctx)
}

func (handle *darwinIPSecHandle) cleanup(ctx context.Context) error {
	script := buildDarwinSetkeyCleanup(handle.config)
	return runSetkey(ctx, handle.setkeyCommand, script)
}

func runSetkey(ctx context.Context, cmdPath string, script string) error {
	cmd := exec.CommandContext(ctx, cmdPath, "-c")
	cmd.Stdin = strings.NewReader(script)
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	// setkey exits 0 even on some parse errors, check stderr/stdout
	msg := strings.TrimSpace(out.String())
	if err != nil {
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("setkey failed: %s", msg)
	}
	if strings.Contains(strings.ToLower(msg), "syntax error") ||
		strings.Contains(strings.ToLower(msg), "invalid") ||
		strings.Contains(strings.ToLower(msg), "permission denied") {
		return fmt.Errorf("setkey error: %s", msg)
	}
	return nil
}

func darwinEncArgs(config IPSecSAConfig) (string, error) {
	switch ipsecEncryptionAlgorithm(config) {
	case "null":
		return "-E simple", nil
	case "aes-cbc":
		return fmt.Sprintf("-E rijndael-cbc 0x%s", hex.EncodeToString(config.EncryptionKey)), nil
	case "des-ede3-cbc":
		return fmt.Sprintf("-E 3des-cbc 0x%s", hex.EncodeToString(config.EncryptionKey)), nil
	default:
		return "", fmt.Errorf("ims: unsupported encryption algorithm %q", config.EncryptionAlgorithm)
	}
}

func darwinAuthArgs(config IPSecSAConfig) (string, error) {
	switch ipsecIntegrityAlgorithm(config) {
	case "hmac-md5-96":
		return fmt.Sprintf("-A hmac-md5 0x%s", hex.EncodeToString(config.IntegrityKey)), nil
	case "hmac-sha-1-96":
		return fmt.Sprintf("-A hmac-sha1 0x%s", hex.EncodeToString(config.IntegrityKey)), nil
	default:
		return "", fmt.Errorf("ims: unsupported integrity algorithm %q", config.IntegrityAlgorithm)
	}
}

func buildDarwinSetkeyInstall(config IPSecSAConfig, u1, u2 uint32) (string, error) {
	enc, err := darwinEncArgs(config)
	if err != nil {
		return "", err
	}
	auth, err := darwinAuthArgs(config)
	if err != nil {
		return "", err
	}
	local := config.LocalIP.String()
	remote := config.RemoteIP.String()

	var sb strings.Builder
	// 4 Transport-mode ESP SAs
	fmt.Fprintf(&sb, "add %s %s esp 0x%08x -m transport -u %d %s %s;\n",
		local, remote, config.PCSCFServerSPI, u1, enc, auth)
	fmt.Fprintf(&sb, "add %s %s esp 0x%08x -m transport -u %d %s %s;\n",
		remote, local, config.UEClientSPI, u1, enc, auth)
	fmt.Fprintf(&sb, "add %s %s esp 0x%08x -m transport -u %d %s %s;\n",
		remote, local, config.UEServerSPI, u2, enc, auth)
	fmt.Fprintf(&sb, "add %s %s esp 0x%08x -m transport -u %d %s %s;\n",
		local, remote, config.PCSCFClientSPI, u2, enc, auth)

	// SPD Policies matching xfrmFlows
	fmt.Fprintf(&sb, "spdadd %s[%d] %s[%d] tcp -P out ipsec esp/transport//unique:%d;\n",
		local, config.UEClientPort, remote, config.PCSCFServerPort, u1)
	fmt.Fprintf(&sb, "spdadd %s[%d] %s[%d] udp -P out ipsec esp/transport//unique:%d;\n",
		local, config.UEClientPort, remote, config.PCSCFServerPort, u1)
	fmt.Fprintf(&sb, "spdadd %s[%d] %s[%d] tcp -P in ipsec esp/transport//unique:%d;\n",
		remote, config.PCSCFServerPort, local, config.UEClientPort, u1)
	fmt.Fprintf(&sb, "spdadd %s[any] %s[%d] tcp -P in ipsec esp/transport//unique:%d;\n",
		remote, local, config.UEServerPort, u2)
	fmt.Fprintf(&sb, "spdadd %s[any] %s[%d] udp -P in ipsec esp/transport//unique:%d;\n",
		remote, local, config.UEServerPort, u2)
	fmt.Fprintf(&sb, "spdadd %s[%d] %s[%d] tcp -P out ipsec esp/transport//unique:%d;\n",
		local, config.UEServerPort, remote, config.PCSCFClientPort, u2)

	return sb.String(), nil
}

func buildDarwinSetkeyCleanup(config IPSecSAConfig) string {
	local := config.LocalIP.String()
	remote := config.RemoteIP.String()
	var sb strings.Builder
	fmt.Fprintf(&sb, "spddelete %s[%d] %s[%d] tcp -P out;\n", local, config.UEClientPort, remote, config.PCSCFServerPort)
	fmt.Fprintf(&sb, "spddelete %s[%d] %s[%d] udp -P out;\n", local, config.UEClientPort, remote, config.PCSCFServerPort)
	fmt.Fprintf(&sb, "spddelete %s[%d] %s[%d] tcp -P in;\n", remote, config.PCSCFServerPort, local, config.UEClientPort)
	fmt.Fprintf(&sb, "spddelete %s[any] %s[%d] tcp -P in;\n", remote, local, config.UEServerPort)
	fmt.Fprintf(&sb, "spddelete %s[any] %s[%d] udp -P in;\n", remote, local, config.UEServerPort)
	fmt.Fprintf(&sb, "spddelete %s[%d] %s[%d] tcp -P out;\n", local, config.UEServerPort, remote, config.PCSCFClientPort)

	fmt.Fprintf(&sb, "delete %s %s esp 0x%08x;\n", local, remote, config.PCSCFServerSPI)
	fmt.Fprintf(&sb, "delete %s %s esp 0x%08x;\n", remote, local, config.UEClientSPI)
	fmt.Fprintf(&sb, "delete %s %s esp 0x%08x;\n", remote, local, config.UEServerSPI)
	fmt.Fprintf(&sb, "delete %s %s esp 0x%08x;\n", local, remote, config.PCSCFClientSPI)
	return sb.String()
}
