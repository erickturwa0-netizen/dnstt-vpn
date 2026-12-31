package com.etuza.engine.api;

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
    int getBoundPort();
    String getLastError();
    boolean isRunning();
    boolean updateKeepAliveInterval(int intervalMs);
    void stopEngine();
}
