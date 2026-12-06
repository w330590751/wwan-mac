//go:build darwin

package modem

/*
#cgo pkg-config: libusb-1.0
#include <libusb.h>
#include <stdlib.h>

static int vocat_probe_device(uint16_t vid, uint16_t pid, int *bus, int *addr) {
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) return 0;
    libusb_device_handle *h = libusb_open_device_with_vid_pid(ctx, vid, pid);
    if (!h) {
        libusb_exit(ctx);
        return 0;
    }
    libusb_device *dev = libusb_get_device(h);
    *bus = libusb_get_bus_number(dev);
    *addr = libusb_get_device_address(dev);
    libusb_close(h);
    libusb_exit(ctx);
    return 1;
}

typedef struct {
    libusb_context *ctx;
    libusb_device_handle *h;
    int iface;
    unsigned char ep_in;
    unsigned char ep_out;
} vocat_usb_handle;

static vocat_usb_handle *vocat_usb_open(uint16_t vid, uint16_t pid, int iface, int *err_out) {
    vocat_usb_handle *u = (vocat_usb_handle *)calloc(1, sizeof(vocat_usb_handle));
    if (!u) { *err_out = LIBUSB_ERROR_NO_MEM; return NULL; }
    int r = libusb_init(&u->ctx);
    if (r != 0) { *err_out = r; free(u); return NULL; }
    u->h = libusb_open_device_with_vid_pid(u->ctx, vid, pid);
    if (!u->h) {
        *err_out = LIBUSB_ERROR_NO_DEVICE;
        libusb_exit(u->ctx);
        free(u);
        return NULL;
    }
    r = libusb_claim_interface(u->h, iface);
    if (r != 0) {
        *err_out = r;
        libusb_close(u->h);
        libusb_exit(u->ctx);
        free(u);
        return NULL;
    }
    u->iface = iface;
    // Find bulk IN / OUT endpoints on the claimed interface
    libusb_device *dev = libusb_get_device(u->h);
    struct libusb_config_descriptor *cfg = NULL;
    if (libusb_get_active_config_descriptor(dev, &cfg) == 0 && cfg != NULL) {
        for (int i = 0; i < cfg->bNumInterfaces; i++) {
            const struct libusb_interface *intf = &cfg->interface[i];
            for (int j = 0; j < intf->num_altsetting; j++) {
                const struct libusb_interface_descriptor *alt = &intf->altsetting[j];
                if (alt->bInterfaceNumber != iface || alt->bAlternateSetting != 0) continue;
                for (int k = 0; k < alt->bNumEndpoints; k++) {
                    const struct libusb_endpoint_descriptor *ep = &alt->endpoint[k];
                    if ((ep->bmAttributes & 0x03) != LIBUSB_TRANSFER_TYPE_BULK) continue;
                    if ((ep->bEndpointAddress & LIBUSB_ENDPOINT_DIR_MASK) == LIBUSB_ENDPOINT_IN) {
                        if (u->ep_in == 0) u->ep_in = ep->bEndpointAddress;
                    } else {
                        if (u->ep_out == 0) u->ep_out = ep->bEndpointAddress;
                    }
                }
            }
        }
        libusb_free_config_descriptor(cfg);
    }
    if (u->ep_in == 0) u->ep_in = 0x84;
    if (u->ep_out == 0) u->ep_out = 0x03;
    *err_out = 0;
    return u;
}

static int vocat_usb_read(vocat_usb_handle *u, unsigned char *buf, int len, unsigned int timeout_ms, int *transferred) {
    return libusb_bulk_transfer(u->h, u->ep_in, buf, len, transferred, timeout_ms);
}

static int vocat_usb_write(vocat_usb_handle *u, unsigned char *buf, int len, unsigned int timeout_ms, int *transferred) {
    return libusb_bulk_transfer(u->h, u->ep_out, buf, len, transferred, timeout_ms);
}

static void vocat_usb_close(vocat_usb_handle *u) {
    if (!u) return;
    if (u->h) {
        libusb_release_interface(u->h, u->iface);
        libusb_close(u->h);
    }
    if (u->ctx) {
        libusb_exit(u->ctx);
    }
    free(u);
}
*/
import "C"

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"go.bug.st/serial"
)

type darwinKnownModem struct {
	VID          uint16
	PID          uint16
	ATInterface  int
	Manufacturer string
	Product      string
}

var darwinKnownModems = []darwinKnownModem{
	{VID: 0x1199, PID: 0x9077, ATInterface: 3, Manufacturer: "Sierra Wireless", Product: "EM7430"},
	{VID: 0x1199, PID: 0x9071, ATInterface: 3, Manufacturer: "Sierra Wireless", Product: "EM7455"},
	{VID: 0x2c7c, PID: 0x0125, ATInterface: 2, Manufacturer: "Quectel", Product: "EC25"},
}

type darwinDiscoverer struct{}

func NewSystemDiscoverer() Discoverer {
	return NewSystemDiscovererWithOptions(DiscoveryOptions{})
}

func NewSystemDiscovererWithOptions(DiscoveryOptions) Discoverer {
	return darwinDiscoverer{}
}

func (darwinDiscoverer) Discover(ctx context.Context) ([]Candidate, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	var out []Candidate
	for _, m := range darwinKnownModems {
		var bus, addr C.int
		if C.vocat_probe_device(C.uint16_t(m.VID), C.uint16_t(m.PID), &bus, &addr) == 0 {
			continue
		}
		path := fmt.Sprintf("libusb://%04x:%04x/%d", m.VID, m.PID, m.ATInterface)
		port := Port{
			Path:            path,
			StablePath:      path,
			Name:            fmt.Sprintf("usb-if%d", m.ATInterface),
			InterfaceNumber: m.ATInterface,
			Role:            PortRoleAT,
		}
		out = append(out, Candidate{
			HardwareKind:  "modem",
			ID:            fmt.Sprintf("usb-%04x-%04x", m.VID, m.PID),
			VendorID:      fmt.Sprintf("%04x", m.VID),
			ProductID:     fmt.Sprintf("%04x", m.PID),
			Manufacturer:  m.Manufacturer,
			Product:       m.Product,
			USBPath:       fmt.Sprintf("darwin-bus%d-addr%d", int(bus), int(addr)),
			USBGeneration: fmt.Sprintf("%d:%d", int(bus), int(addr)),
			ATPort:        port,
			Ports:         []Port{port},
		})
	}
	return out, nil
}

func openSerialTransport(path string, baudRate int) (Transport, error) {
	if strings.HasPrefix(path, "libusb://") {
		return openLibusbTransport(path)
	}
	return serial.Open(path, &serial.Mode{
		BaudRate: baudRate,
		DataBits: 8,
		Parity:   serial.NoParity,
		StopBits: serial.OneStopBit,
	})
}

type libusbTransport struct {
	mu      sync.Mutex
	handle  *C.vocat_usb_handle
	closed  bool
	timeout time.Duration
	pending []byte
}

func openLibusbTransport(path string) (Transport, error) {
	// Format: libusb://1199:9077/3
	spec := strings.TrimPrefix(path, "libusb://")
	parts := strings.Split(spec, "/")
	if len(parts) != 2 {
		return nil, fmt.Errorf("invalid libusb path %q", path)
	}
	vp := strings.Split(parts[0], ":")
	if len(vp) != 2 {
		return nil, fmt.Errorf("invalid libusb vid:pid %q", parts[0])
	}
	vid, err := strconv.ParseUint(vp[0], 16, 16)
	if err != nil {
		return nil, fmt.Errorf("invalid vid: %w", err)
	}
	pid, err := strconv.ParseUint(vp[1], 16, 16)
	if err != nil {
		return nil, fmt.Errorf("invalid pid: %w", err)
	}
	iface, err := strconv.Atoi(parts[1])
	if err != nil {
		return nil, fmt.Errorf("invalid iface: %w", err)
	}

	var cerr C.int
	h := C.vocat_usb_open(C.uint16_t(vid), C.uint16_t(pid), C.int(iface), &cerr)
	if h == nil {
		return nil, fmt.Errorf("libusb open %04x:%04x if%d failed: %s",
			vid, pid, iface, C.GoString(C.libusb_error_name(cerr)))
	}
	return &libusbTransport{
		handle:  h,
		timeout: 100 * time.Millisecond,
	}, nil
}

func (t *libusbTransport) Read(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed || t.handle == nil {
		return 0, io.EOF
	}
	if len(t.pending) > 0 {
		n := copy(p, t.pending)
		t.pending = t.pending[n:]
		return n, nil
	}
	ms := uint(t.timeout / time.Millisecond)
	if ms == 0 {
		ms = 100
	}
	buf := make([]byte, 4096)
	var transferred C.int
	r := C.vocat_usb_read(t.handle, (*C.uchar)(unsafe.Pointer(&buf[0])), C.int(len(buf)), C.uint(ms), &transferred)
	if transferred > 0 {
		got := buf[:int(transferred)]
		n := copy(p, got)
		if n < len(got) {
			t.pending = append(t.pending[:0], got[n:]...)
		}
		return n, nil
	}
	if r == C.LIBUSB_ERROR_TIMEOUT {
		return 0, nil
	}
	if r != 0 {
		return 0, fmt.Errorf("libusb read: %s", C.GoString(C.libusb_error_name(r)))
	}
	return 0, nil
}

func (t *libusbTransport) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed || t.handle == nil {
		return 0, errors.New("libusb transport closed")
	}
	if len(p) == 0 {
		return 0, nil
	}
	var transferred C.int
	r := C.vocat_usb_write(t.handle, (*C.uchar)(unsafe.Pointer(&p[0])), C.int(len(p)), 2000, &transferred)
	if r != 0 {
		return int(transferred), fmt.Errorf("libusb write: %s", C.GoString(C.libusb_error_name(r)))
	}
	return int(transferred), nil
}

func (t *libusbTransport) Drain() error {
	return nil
}

func (t *libusbTransport) ResetInputBuffer() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.pending = nil
	if t.closed || t.handle == nil {
		return nil
	}
	buf := make([]byte, 4096)
	for i := 0; i < 4; i++ {
		var transferred C.int
		r := C.vocat_usb_read(t.handle, (*C.uchar)(unsafe.Pointer(&buf[0])), C.int(len(buf)), 40, &transferred)
		if r != 0 || transferred == 0 {
			break
		}
	}
	return nil
}

func (t *libusbTransport) SetReadTimeout(d time.Duration) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if d <= 0 {
		d = 100 * time.Millisecond
	}
	t.timeout = d
	return nil
}

func (t *libusbTransport) Close() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return nil
	}
	t.closed = true
	if t.handle != nil {
		C.vocat_usb_close(t.handle)
		t.handle = nil
	}
	return nil
}
