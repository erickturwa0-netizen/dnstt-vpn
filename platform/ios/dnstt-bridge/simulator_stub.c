#include "etuza_ios_dnstt_bridge.h"

#include <stdlib.h>
#include <string.h>

/*
 * The iOS Simulator cannot run the Go DNSTT client build used on physical
 * iPhone/iPad devices. These symbols satisfy the extension linker while
 * making the unsupported simulator path fail explicitly and safely.
 * Slipstream + SSH remains available through the native Rust bridge.
 */
static const char kSimulatorUnavailable[] =
    "DNSTT is unavailable in the iOS Simulator. Use a physical iPhone or iPad.";

EtuzaDnsttHandle EtuzaDnsttStart(
    const char *resolver,
    const char *domain,
    const char *public_key,
    uint16_t listen_port
) {
    (void)resolver;
    (void)domain;
    (void)public_key;
    (void)listen_port;
    return (EtuzaDnsttHandle)0;
}

void EtuzaDnsttStop(EtuzaDnsttHandle handle) {
    (void)handle;
}

char *EtuzaDnsttCopyLastError(void) {
    const size_t length = sizeof(kSimulatorUnavailable);
    char *message = (char *)malloc(length);
    if (message != NULL) {
        memcpy(message, kSimulatorUnavailable, length);
    }
    return message;
}

void EtuzaDnsttFreeCString(char *value) {
    free(value);
}
