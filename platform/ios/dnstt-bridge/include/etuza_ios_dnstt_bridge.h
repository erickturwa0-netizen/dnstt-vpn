#ifndef ETUZA_IOS_DNSTT_BRIDGE_H
#define ETUZA_IOS_DNSTT_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef uintptr_t EtuzaDnsttHandle;

// Starts the DNSTT client in-process. Returns 0 on error, otherwise a handle.
// The local TCP listener is bound to 127.0.0.1:<listen_port>.
EtuzaDnsttHandle EtuzaDnsttStart(
    const char *resolver,
    const char *domain,
    const char *public_key,
    uint16_t listen_port
);

void EtuzaDnsttStop(EtuzaDnsttHandle handle);
char *EtuzaDnsttCopyLastError(void);
void EtuzaDnsttFreeCString(char *value);

#ifdef __cplusplus
}
#endif

#endif
