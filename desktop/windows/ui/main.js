const status = document.querySelector("#status");
const server = document.querySelector("#server");

// This is intentionally a UI-only scaffold. Do not report a VPN connection
// until the native Windows TUN service and shared tunnel core are integrated.
status.textContent = "Desktop shell ready · tunnel engine not connected";
server.textContent = "Waiting for website profile integration";
