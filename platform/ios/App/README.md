# ETUZA iPhone and iPad host app

The Xcode project is generated from project.yml with XcodeGen. It contains the
containing iOS app and the Packet Tunnel Provider extension. The host app
provides **Update Servers**, authenticates with a low-privilege Supabase
anonymous session, and reads enabled DNSTT + SSH and Slipstream + SSH profiles
from the same ETUZA website API used by Android and desktop.

All profile secrets returned by the website are stored in the iOS Keychain.
The SwiftUI list only renders profile names, tunnel types, endpoints and the
website's access-code state. Server credentials are not shown in the UI.

The Connect action is intentionally not offered yet. The Packet Tunnel Provider
requires a running local DNSTT/SSH or Slipstream/SSH service and a local SOCKS5
endpoint before it can be started. The existing iOS Rust packet bridge does
not start those tunnel transports by itself. A working VPN release also needs
Apple Network Extension provisioning and end-to-end iPhone/iPad testing.

## Build for iOS Simulator

From the repository root on macOS:

1. Build the Rust bridge for aarch64-apple-ios-sim.
2. Copy libetuza_ios_packet_bridge.a to platform/ios/build/iphonesimulator/.
3. Install XcodeGen and run xcodegen generate --spec platform/ios/project.yml.
4. Run xcodebuild -project platform/ios/ETUZATunnelPlus.xcodeproj -scheme ETUZATunnelPlus -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build.
