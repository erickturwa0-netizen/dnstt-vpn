#!/usr/bin/env python3
import json
from pathlib import Path

root = Path(__file__).resolve().parents[1] / 'android'
settings_path = root / 'settings.gradle'
settings_lines = settings_path.read_text(encoding='utf-8').splitlines()
settings_lines = [line for line in settings_lines if not (line.strip().startswith('include ') and ':engine-' in line)]
settings_lines.append('include ":engine-api", ":engine-dnstt", ":engine-slipstream", ":engine-xray", ":engine-hysteria2", ":engine-catalog"')
settings_path.write_text(chr(10).join(settings_lines) + chr(10), encoding='utf-8')

catalog = root / 'engine-catalog'
(catalog / 'src/main/assets').mkdir(parents=True, exist_ok=True)
(catalog / 'src/main').mkdir(parents=True, exist_ok=True)
(catalog / 'build.gradle').write_text('''plugins {
    id "com.android.library"
}
android {
    namespace "com.etuza.tunnelplus.engine.catalog"
    compileSdk 34
    defaultConfig { minSdk 24 }
}
''', encoding='utf-8')
(catalog / 'src/main/AndroidManifest.xml').write_text('''<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application android:allowBackup="false" />
</manifest>
''', encoding='utf-8')

engines = [
 {"id":"dnstt","name":"DNSTT","library":"libdnstt.so","status":"available","module":"engine-dnstt","abi":["armeabi-v7a","arm64-v8a","x86_64"]},
 {"id":"slipstream","name":"Slipstream","library":"libslipstream.so","status":"available","module":"engine-slipstream","abi":["armeabi-v7a","arm64-v8a","x86_64"]},
 {"id":"ssh-stripe","name":"SSH Stripe","library":"libsshstripe.so","status":"planned","module":"engine-ssh-stripe"},
 {"id":"udp-custom","name":"UDP Custom","library":"libudpcustom.so","status":"planned","module":"engine-udp-custom"},
 {"id":"xray","name":"Xray","library":"libxray.so","status":"available","module":"engine-xray","abi":["armeabi-v7a","arm64-v8a","x86_64"]},
 {"id":"wireguard","name":"WireGuard","library":"libwg.so","status":"planned","module":"engine-wireguard"},
 {"id":"wireguard-go","name":"WireGuard Go","library":"libwg-go.so","status":"planned","module":"engine-wireguard-go","variantOf":"wireguard"},
 {"id":"openvpn-bridge","name":"OpenVPN Bridge","library":"libovpn_bridge.so","status":"planned","module":"engine-openvpn-bridge"},
 {"id":"eclipse","name":"Eclipse","library":"libeclipse.so","status":"planned","module":"engine-eclipse"},
 {"id":"am-go","name":"AM Go","library":"libam-go.so","status":"planned","module":"engine-am-go"},
 {"id":"hysteria2","name":"Hysteria 2","library":None,"status":"available","module":"engine-hysteria2","abi":["armeabi-v7a","arm64-v8a","x86_64"]},
 {"id":"dnsx","name":"DNSX","library":None,"status":"needs-upstream-identification","module":"engine-dnsx"},
 {"id":"magic-dns","name":"Magic DNS","library":None,"status":"needs-specification","module":"engine-magic-dns"},
 {"id":"xhttpudp","name":"XHTTPUDP","library":None,"status":"needs-upstream-identification","module":"engine-xhttpudp"},
 {"id":"smartuk","name":"SmartUK","library":None,"status":"needs-upstream-identification","module":"engine-smartuk"},
 {"id":"magic-http","name":"Magic HTTP","library":None,"status":"needs-specification","module":"engine-magic-http"},
 {"id":"magic-ws","name":"Magic WS","library":None,"status":"needs-specification","module":"engine-magic-ws"},
 {"id":"magic-udp","name":"Magic UDP","library":None,"status":"needs-specification","module":"engine-magic-udp"}
]
transports = [
 {"id":"sni","name":"SNI","layer":"tls-extension","status":"planned"},
 {"id":"tls-1.2","name":"TLS 1.2","layer":"security","status":"planned"},
 {"id":"tls-1.3","name":"TLS 1.3","layer":"security","status":"planned"},
 {"id":"ssh","name":"SSH","layer":"tunnel-authentication","status":"available-for-current-ssh-profiles"},
 {"id":"ssh-tls","name":"SSH over TLS","layer":"transport-wrapper","status":"planned"},
 {"id":"ssl-tunnel","name":"SSL Tunnel","layer":"transport-wrapper","status":"planned"},
 {"id":"websocket","name":"WebSocket","layer":"transport","status":"planned"},
 {"id":"websocket-tls","name":"WebSocket + TLS","layer":"transport-security","status":"planned"},
 {"id":"http-upgrade","name":"HTTP Upgrade","layer":"transport","status":"planned"},
 {"id":"http-connect","name":"HTTP CONNECT","layer":"transport","status":"planned"},
 {"id":"grpc-tls","name":"gRPC + TLS","layer":"transport-security","status":"planned"},
 {"id":"xhttp-tls","name":"XHTTP + TLS","layer":"transport-security","status":"planned"},
 {"id":"reality","name":"REALITY","layer":"xray-security","status":"planned"},
 {"id":"xtls-vision","name":"XTLS Vision","layer":"xray-transport-security","status":"planned"},
 {"id":"tls-fingerprint","name":"TLS Fingerprint / ClientHello","layer":"tls-option","status":"planned"},
 {"id":"alpn","name":"ALPN","layer":"tls-extension","status":"planned"},
 {"id":"sni-fragmentation","name":"SNI Fragmentation","layer":"tls-option","status":"planned"}
]
(catalog / 'src/main/assets/engines.json').write_text(json.dumps({"schemaVersion":1,"engines":engines}, indent=2) + chr(10), encoding='utf-8')
(catalog / 'src/main/assets/transports.json').write_text(json.dumps({"schemaVersion":1,"transports":transports}, indent=2) + chr(10), encoding='utf-8')

build_path = root / 'build.gradle'
build_lines = build_path.read_text(encoding='utf-8').splitlines()
updated = []
for line in build_lines:
    if 'project.name in [' in line and 'engine-api' in line:
        updated.append('    if (!(project.name in ["engine-api", "engine-dnstt", "engine-slipstream", "engine-xray", "engine-hysteria2", "engine-catalog"])) {')
    else:
        updated.append(line)
build_path.write_text(chr(10).join(updated) + chr(10), encoding='utf-8')

app_build = root / 'app/build.gradle'
app_text = app_build.read_text(encoding='utf-8')
if 'implementation project(":engine-catalog")' not in app_text:
    app_text = app_text.replace('implementation project(":engine-api")', 'implementation project(":engine-api")\n    implementation project(":engine-catalog")')
app_build.write_text(app_text, encoding='utf-8')
print('Configured ETUZA engine catalog with all requested engines and transport/security options.')
