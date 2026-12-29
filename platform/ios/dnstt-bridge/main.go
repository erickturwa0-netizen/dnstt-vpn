package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

import (
	"fmt"
	"net"
	"sync"
	"runtime/cgo"
	"unsafe"

	"www.bamsoftware.com/git/dnstt.git/mobile"
)

var lastError struct {
	sync.Mutex
	value string
}

func setLastError(err error) {
	lastError.Lock()
	defer lastError.Unlock()
	lastError.value = err.Error()
}

//export EtuzaDnsttStart
func EtuzaDnsttStart(resolver *C.char, domain *C.char, publicKey *C.char, listenPort C.uint16_t) C.uintptr_t {
	if resolver == nil || domain == nil || publicKey == nil || listenPort == 0 {
		setLastError(fmt.Errorf("invalid DNSTT start arguments"))
		return 0
	}
	listenAddress := net.JoinHostPort("127.0.0.1", fmt.Sprintf("%d", uint16(listenPort)))
	client, err := mobile.NewClient(
		C.GoString(resolver),
		C.GoString(domain),
		C.GoString(publicKey),
		listenAddress,
	)
	if err != nil {
		setLastError(fmt.Errorf("DNSTT configuration failed: %w", err))
		return 0
	}
	if err := client.Start(); err != nil {
		setLastError(fmt.Errorf("DNSTT could not establish its DNS tunnel: %w", err))
		return 0
	}
	lastError.Lock()
	lastError.value = ""
	lastError.Unlock()
	return C.uintptr_t(cgo.NewHandle(client))
}

//export EtuzaDnsttStop
func EtuzaDnsttStop(handle C.uintptr_t) {
	if handle == 0 {
		return
	}
	value := cgo.Handle(handle).Value()
	if client, ok := value.(*mobile.DnsttClient); ok && client != nil {
		client.Stop()
	}
	cgo.Handle(handle).Delete()
}

//export EtuzaDnsttCopyLastError
func EtuzaDnsttCopyLastError() *C.char {
	lastError.Lock()
	value := lastError.value
	lastError.Unlock()
	return C.CString(value)
}

//export EtuzaDnsttFreeCString
func EtuzaDnsttFreeCString(value *C.char) {
	if value != nil {
		C.free(unsafe.Pointer(value))
	}
}

func main() {}
