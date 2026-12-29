#ifndef ETUZA_IOS_PACKET_BRIDGE_H
#define ETUZA_IOS_PACKET_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct EtuzaIosEngineHandle EtuzaIosEngineHandle;

typedef struct EtuzaIosEngineStats {
    uint64_t uploaded_bytes;
    uint64_t downloaded_bytes;
    uint64_t tcp_connections;
    uint64_t tcp_failures;
    uint64_t dns_queries;
    uint64_t dns_failures;
    uint64_t unsupported_udp_packets;
} EtuzaIosEngineStats;

// protocol: 0 = DNSTT + SSH, 1 = Slipstream + SSH.
// A local SOCKS5 service must already be listening at proxy_host:proxy_port.
EtuzaIosEngineHandle *etuza_ios_engine_start(
    const char *proxy_host, uint16_t proxy_port, uint16_t mtu, uint8_t protocol);

// Connects SSH over an already-running local DNSTT/Slipstream TCP listener,
// verifies its pinned host-key SHA256 fingerprint, creates a loopback SOCKS5
// proxy and starts the packet engine. Returns null unless the full path is ready.
EtuzaIosEngineHandle *etuza_ios_engine_start_ssh(
    uint16_t transport_port,
    const char *ssh_username,
    const char *ssh_password,
    const char *expected_host_key_sha256,
    uint16_t mtu,
    uint8_t protocol);

// Starts native Slipstream QUIC, then SSH/SOCKS5, then the packet engine.
EtuzaIosEngineHandle *etuza_ios_engine_start_slipstream(
    const char *resolver_host,
    uint16_t resolver_port,
    const char *domain,
    uint16_t keep_alive_interval,
    const char *congestion_control,
    uint8_t authoritative_mode,
    const char *ssh_username,
    const char *ssh_password,
    const char *expected_host_key_sha256,
    uint16_t mtu);

int32_t etuza_ios_engine_push_packet(
    EtuzaIosEngineHandle *handle, const uint8_t *packet, size_t length);

int32_t etuza_ios_engine_read_packet(
    EtuzaIosEngineHandle *handle, uint8_t *buffer, size_t capacity, size_t *output_length);

int32_t etuza_ios_engine_copy_error(
    EtuzaIosEngineHandle *handle, char *buffer, size_t capacity, size_t *output_length);

int32_t etuza_ios_engine_read_stats(
    EtuzaIosEngineHandle *handle, EtuzaIosEngineStats *output);

void etuza_ios_engine_stop(EtuzaIosEngineHandle *handle);

#ifdef __cplusplus
}
#endif

#endif
