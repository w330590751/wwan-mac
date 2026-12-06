//go:build darwin

package ike

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

const (
	darwinUTUNControlName        = "com.apple.net.utun_control"
	darwinCTLIOCGINFO            = 0xc0644e03
	darwinUTUNOptIfname          = 2
	darwinTunnelMTU              = 1380
	darwinTunnelCompatIPv6MTU    = 1280
	darwinTunnelCompatIPv4MTU    = 1160
	darwinTunnelPollInterval     = 100 * time.Millisecond
)

type darwinCtlInfo struct {
	ID   uint32
	Name [96]byte
}

type darwinUserspaceInstaller struct{}

func defaultChildSAInstaller() ChildSAInstaller {
	return darwinUserspaceInstaller{}
}

type darwinCleanupCmd struct {
	operation string
	bin       string
	args      []string
}

type darwinUserspaceHandle struct {
	config     ChildSAConfig
	tunnel     *espTunnel
	tun        *os.File
	tunFD      int
	relay      NATTPacketRelay
	runContext context.Context
	cancel     context.CancelFunc
	wait       sync.WaitGroup
	cancelOnce sync.Once
	closeOnce  sync.Once

	mu          sync.Mutex
	closed      bool
	terminalErr error
	failures    chan error
	cleanup     []darwinCleanupCmd
}

func (*darwinUserspaceHandle) DataplaneMode() string { return "userspace" }

func (darwinUserspaceInstaller) Install(
	ctx context.Context,
	config ChildSAConfig,
) (ChildSAHandle, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if config.Relay == nil {
		return nil, errors.New("ike: user-space ESP requires a NAT-T packet relay")
	}
	if !config.UDPEncapsulation {
		return nil, errors.New("ike: user-space ESP relay requires negotiated UDP encapsulation")
	}
	if len(config.PCSCF) == 0 {
		return nil, errors.New("ike: user-space ESP requires at least one negotiated P-CSCF address")
	}
	if config.InnerLocalIPv4 == nil && config.InnerLocalIPv6 == nil {
		return nil, errors.New("ike: user-space ESP requires an assigned inner address")
	}

	tunnel, err := newESPTunnel(config, nil)
	if err != nil {
		return nil, err
	}
	tun, actualName, err := openDarwinUTUN()
	if err != nil {
		return nil, err
	}
	config.Name = actualName
	runContext, cancel := context.WithCancel(context.Background())
	handle := &darwinUserspaceHandle{
		config:     config,
		tunnel:     tunnel,
		tun:        tun,
		tunFD:      int(tun.Fd()),
		relay:      config.Relay,
		runContext: runContext,
		cancel:     cancel,
		failures:   make(chan error, 1),
	}
	if err := handle.configure(ctx); err != nil {
		cancel()
		_ = handle.cleanupNetwork(context.Background())
		_ = tun.Close()
		return nil, err
	}
	handle.wait.Add(2)
	go handle.copyTUNToRelay()
	go handle.copyRelayToTUN()
	return handle, nil
}

func openDarwinUTUN() (*os.File, string, error) {
	fd, err := unix.Socket(unix.AF_SYSTEM, unix.SOCK_DGRAM, 2 /* SYSPROTO_CONTROL */)
	if err != nil {
		return nil, "", fmt.Errorf("ike: create utun socket (sudo required): %w", err)
	}
	var info darwinCtlInfo
	copy(info.Name[:], darwinUTUNControlName)
	_, _, errno := unix.Syscall(
		unix.SYS_IOCTL,
		uintptr(fd),
		uintptr(darwinCTLIOCGINFO),
		uintptr(unsafe.Pointer(&info)),
	)
	if errno != 0 {
		_ = unix.Close(fd)
		return nil, "", fmt.Errorf("ike: ioctl CTLIOCGINFO: %w", errno)
	}
	addr := &unix.SockaddrCtl{
		ID:   info.ID,
		Unit: 0, // auto-assign next free utun unit
	}
	if err := unix.Connect(fd, addr); err != nil {
		_ = unix.Close(fd)
		return nil, "", fmt.Errorf("ike: connect utun (run with sudo): %w", err)
	}
	name, err := unix.GetsockoptString(fd, 2 /* SYSPROTO_CONTROL */, darwinUTUNOptIfname)
	if err != nil {
		_ = unix.Close(fd)
		return nil, "", fmt.Errorf("ike: get utun name: %w", err)
	}
	name = strings.TrimRight(name, "\x00")
	if err := unix.SetNonblock(fd, true); err != nil {
		_ = unix.Close(fd)
		return nil, "", fmt.Errorf("ike: set utun nonblock: %w", err)
	}
	file := os.NewFile(uintptr(fd), name)
	if file == nil {
		_ = unix.Close(fd)
		return nil, "", errors.New("ike: create utun file handle")
	}
	return file, name, nil
}

func darwinMTU(config ChildSAConfig) int {
	if !config.MTUCompatibility {
		return darwinTunnelMTU
	}
	if config.InnerLocalIPv6 != nil {
		return darwinTunnelCompatIPv6MTU
	}
	return darwinTunnelCompatIPv4MTU
}

func (handle *darwinUserspaceHandle) logger() *slog.Logger {
	if handle.config.Logger != nil {
		return handle.config.Logger
	}
	return slog.Default()
}

func (handle *darwinUserspaceHandle) runCmd(ctx context.Context, op, bin string, args ...string) error {
	cmd := exec.CommandContext(ctx, bin, args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("ike: %s: %s", op, msg)
	}
	return nil
}

func (handle *darwinUserspaceHandle) recordCleanup(op, bin string, args ...string) {
	handle.cleanup = append(handle.cleanup, darwinCleanupCmd{
		operation: op,
		bin:       bin,
		args:      append([]string(nil), args...),
	})
}

func (handle *darwinUserspaceHandle) configure(ctx context.Context) error {
	name := handle.config.Name
	mtu := strconv.Itoa(darwinMTU(handle.config))

	if handle.config.InnerLocalIPv4 != nil {
		ip4 := handle.config.InnerLocalIPv4.String()
		if err := handle.runCmd(ctx, "configure utun IPv4", "/sbin/ifconfig",
			name, "inet", ip4, ip4, "mtu", mtu, "up"); err != nil {
			return err
		}
		for _, pcscf := range handle.config.PCSCF {
			if pcscf.To4() == nil {
				continue
			}
			dst := pcscf.String()
			_ = handle.runCmd(ctx, "delete stale IPv4 route", "/sbin/route", "-n", "delete", "-host", dst)
			if err := handle.runCmd(ctx, "add IPv4 P-CSCF route", "/sbin/route",
				"-n", "add", "-host", dst, "-interface", name); err != nil {
				return err
			}
			handle.recordCleanup("remove IPv4 P-CSCF route", "/sbin/route", "-n", "delete", "-host", dst)
		}
	}

	if handle.config.InnerLocalIPv6 != nil {
		ip6 := handle.config.InnerLocalIPv6.String()
		prefix := handle.config.InnerIPv6Prefix
		if prefix == 0 || prefix > 128 {
			prefix = 128
		}
		if err := handle.runCmd(ctx, "configure utun IPv6", "/sbin/ifconfig",
			name, "inet6", fmt.Sprintf("%s/%d", ip6, prefix), "mtu", mtu, "up"); err != nil {
			return err
		}
		for _, pcscf := range handle.config.PCSCF {
			if pcscf.To4() != nil || pcscf.To16() == nil {
				continue
			}
			dst := pcscf.String()
			_ = handle.runCmd(ctx, "delete stale IPv6 route", "/sbin/route", "-n", "delete", "-inet6", "-host", dst)
			if err := handle.runCmd(ctx, "add IPv6 P-CSCF route", "/sbin/route",
				"-n", "add", "-inet6", "-host", dst, "-interface", name); err != nil {
				return err
			}
			handle.recordCleanup("remove IPv6 P-CSCF route", "/sbin/route", "-n", "delete", "-inet6", "-host", dst)
		}
	}
	return nil
}

func (handle *darwinUserspaceHandle) copyTUNToRelay() {
	defer handle.wait.Done()
	buffer := make([]byte, 65535)
	for {
		count, err := readDarwinUTUN(handle.runContext, handle.tunFD, buffer)
		if err != nil {
			if handle.runContext.Err() == nil && !errors.Is(err, os.ErrClosed) {
				handle.fail(fmt.Errorf("ike: read utun packet: %w", err))
			}
			return
		}
		if count <= 4 {
			continue
		}
		// Strip 4-byte macOS utun AF header
		pkt := buffer[4:count]
		if !userspaceOutboundPacketAllowed(pkt, handle.config) {
			continue
		}
		protected, err := handle.tunnel.seal(pkt)
		if err != nil {
			if errors.Is(err, errESPPolicyDrop) {
				continue
			}
			handle.fail(err)
			return
		}
		if err := handle.relay.SendESP(handle.runContext, protected); err != nil {
			if handle.runContext.Err() != nil {
				return
			}
			if errors.Is(err, unix.EMSGSIZE) {
				continue
			}
			handle.fail(fmt.Errorf("ike: relay outbound ESP: %w", err))
			return
		}
	}
}

func (handle *darwinUserspaceHandle) copyRelayToTUN() {
	defer handle.wait.Done()
	buffer := make([]byte, 65535)
	outBuf := make([]byte, 65535)
	for {
		count, err := handle.relay.ReceiveESP(handle.runContext, buffer)
		if err != nil {
			if handle.runContext.Err() == nil {
				handle.fail(fmt.Errorf("ike: relay inbound ESP: %w", err))
			}
			return
		}
		cleartext, err := handle.tunnel.open(buffer[:count])
		if err != nil {
			continue
		}
		if !userspaceInboundPacketAllowed(cleartext) || len(cleartext) < 1 {
			continue
		}
		var af uint32
		switch cleartext[0] >> 4 {
		case 4:
			af = unix.AF_INET
		case 6:
			af = unix.AF_INET6
		default:
			continue
		}
		binary.BigEndian.PutUint32(outBuf[:4], af)
		n := copy(outBuf[4:], cleartext)
		if err := writeDarwinUTUN(handle.runContext, handle.tunFD, outBuf[:4+n]); err != nil {
			if handle.runContext.Err() == nil && !errors.Is(err, os.ErrClosed) {
				handle.fail(fmt.Errorf("ike: write utun packet: %w", err))
			}
			return
		}
	}
}

func pollDarwinUTUN(ctx context.Context, fd int, events int16) (bool, error) {
	if err := ctx.Err(); err != nil {
		return false, err
	}
	pfd := []unix.PollFd{{Fd: int32(fd), Events: events}}
	n, err := unix.Poll(pfd, int(darwinTunnelPollInterval/time.Millisecond))
	if errors.Is(err, unix.EINTR) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if n == 0 {
		return false, nil
	}
	if pfd[0].Revents&(unix.POLLERR|unix.POLLHUP|unix.POLLNVAL) != 0 {
		return false, os.ErrClosed
	}
	return pfd[0].Revents&events != 0, nil
}

func readDarwinUTUN(ctx context.Context, fd int, buf []byte) (int, error) {
	for {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		ready, err := pollDarwinUTUN(ctx, fd, unix.POLLIN)
		if err != nil {
			return 0, err
		}
		if !ready {
			continue
		}
		n, err := unix.Read(fd, buf)
		if errors.Is(err, unix.EINTR) || errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EWOULDBLOCK) {
			continue
		}
		return n, err
	}
}

func writeDarwinUTUN(ctx context.Context, fd int, pkt []byte) error {
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		ready, err := pollDarwinUTUN(ctx, fd, unix.POLLOUT)
		if err != nil {
			return err
		}
		if !ready {
			continue
		}
		_, err = unix.Write(fd, pkt)
		if errors.Is(err, unix.EINTR) || errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EWOULDBLOCK) {
			continue
		}
		return err
	}
}

func (handle *darwinUserspaceHandle) fail(err error) {
	handle.mu.Lock()
	notify := false
	if handle.terminalErr == nil {
		handle.terminalErr = err
		notify = true
	}
	handle.mu.Unlock()
	if notify {
		select {
		case handle.failures <- err:
		default:
		}
	}
	handle.cancelRun()
}

func (handle *darwinUserspaceHandle) Failures() <-chan error {
	return handle.failures
}

func (handle *darwinUserspaceHandle) cancelRun() {
	handle.cancelOnce.Do(func() {
		handle.cancel()
	})
}

func (handle *darwinUserspaceHandle) closeTUN() {
	handle.closeOnce.Do(func() {
		_ = handle.tun.Close()
	})
}

func (handle *darwinUserspaceHandle) Close(ctx context.Context) error {
	handle.mu.Lock()
	if handle.closed {
		handle.mu.Unlock()
		return nil
	}
	handle.closed = true
	handle.mu.Unlock()

	handle.cancelRun()
	handle.wait.Wait()
	cleanupErr := handle.cleanupNetwork(ctx)
	handle.closeTUN()
	return cleanupErr
}

func (handle *darwinUserspaceHandle) cleanupNetwork(ctx context.Context) error {
	if ctx == nil || ctx.Err() != nil {
		ctx = context.Background()
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var errs []error
	for i := len(handle.cleanup) - 1; i >= 0; i-- {
		item := handle.cleanup[i]
		if err := handle.runCmd(ctx, item.operation, item.bin, item.args...); err != nil {
			errs = append(errs, err)
		}
	}
	handle.cleanup = nil
	return errors.Join(errs...)
}

var _ ChildSAInstaller = darwinUserspaceInstaller{}
var _ ChildSAHandle = (*darwinUserspaceHandle)(nil)
var _ DataplaneEvidence = (*darwinUserspaceHandle)(nil)
var _ DataplaneFailureNotifier = (*darwinUserspaceHandle)(nil)
