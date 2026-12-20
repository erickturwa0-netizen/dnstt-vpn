package mobile

import (
    "fmt"
    "log"
    "strings"
    "sync"

    libv2ray "github.com/2dust/AndroidLibXrayLite"
)

var (
    xrayVlessMu sync.Mutex
    xrayVlessController *libv2ray.CoreController
)

type xrayVlessCallback struct{}

func (xrayVlessCallback) Startup() int {
    log.Printf("Xray VLESS core started")
    return 0
}

func (xrayVlessCallback) Shutdown() int {
    log.Printf("Xray VLESS core stopped")
    return 0
}

func (xrayVlessCallback) OnEmitStatus(status int, message string) int {
    if strings.TrimSpace(message) != "" {
        log.Printf("Xray VLESS status=%d: %s", status, message)
    }
    return 0
}

// StartXrayVless starts Xray-core from a JSON configuration.
// It shares the DNSTT Go Mobile package to avoid duplicate libgojni.so files.
func StartXrayVless(configJSON string) error {
    if strings.TrimSpace(configJSON) == "" {
        return fmt.Errorf("Xray configuration is empty")
    }

    xrayVlessMu.Lock()
    defer xrayVlessMu.Unlock()
    if xrayVlessController != nil && xrayVlessController.GetIsRunning() {
        return nil
    }

    controller := libv2ray.NewCoreController(xrayVlessCallback{})
    if err := controller.StartLoop(configJSON, 0); err != nil {
        return fmt.Errorf("start Xray VLESS core: %w", err)
    }
    xrayVlessController = controller
    return nil
}

// StopXrayVless stops the Xray core if it is running.
func StopXrayVless() error {
    xrayVlessMu.Lock()
    controller := xrayVlessController
    xrayVlessController = nil
    xrayVlessMu.Unlock()
    if controller == nil || !controller.GetIsRunning() {
        return nil
    }
    if err := controller.StopLoop(); err != nil {
        return fmt.Errorf("stop Xray VLESS core: %w", err)
    }
    return nil
}

// IsXrayVlessRunning reports whether the Xray core is running.
func IsXrayVlessRunning() bool {
    xrayVlessMu.Lock()
    controller := xrayVlessController
    xrayVlessMu.Unlock()
    return controller != nil && controller.GetIsRunning()
}
