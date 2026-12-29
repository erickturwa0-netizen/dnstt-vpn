#include <TargetConditionals.h>
#if TARGET_OS_SIMULATOR
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "../dnstt-bridge/include/etuza_ios_dnstt_bridge.h"

// The Go DNSTT static library is built for physical iPhone/iPad targets.
// The simulator app remains buildable, but its stub refuses tunnel startup.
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
    return 0;
}

void EtuzaDnsttStop(EtuzaDnsttHandle handle) {
    (void)handle;
}

char *EtuzaDnsttCopyLastError(void) {
    const char *message = "The in-process DNSTT bridge is available on physical iPhone and iPad builds; simulator tunnel startup is disabled.";
    size_t length = strlen(message) + 1;
    char *copy = (char *)malloc(length);
    if (copy != NULL) {
        memcpy(copy, message, length);
    }
    return copy;
}

void EtuzaDnsttFreeCString(char *value) {
    free(value);
}

#endif
