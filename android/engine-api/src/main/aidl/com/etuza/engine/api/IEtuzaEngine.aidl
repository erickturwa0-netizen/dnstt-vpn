package com.etuza.engine.api;

import android.os.ParcelFileDescriptor;

interface IEtuzaEngine {
    int getProtocolVersion();
    String getEngineId();
    boolean startDnstt(String dnsServer, String tunnelDomain, String publicKeyHex, String listenAddress);
    boolean startSlipstream(
        String domain,
        String dnsServer,
        int preferredPort,
        boolean authoritative,
        in String[] resolverCandidates,
        int keepAliveInterval,
        String congestionControl,
        boolean gso
    );
    boolean startXray(String configJson, in ParcelFileDescriptor tunFile);
    int getBoundPort();
    String getLastError();
    boolean isRunning();
    boolean updateKeepAliveInterval(int intervalMs);
    void stopEngine();
}
