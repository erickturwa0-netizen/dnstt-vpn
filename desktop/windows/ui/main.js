const status = document.querySelector("#status");
const server = document.querySelector("#server");
const fileInput = document.querySelector("#etuza-file");
const importButton = document.querySelector("#import-etuza");
const exportButton = document.querySelector("#export-etuza");
const profileStatus = document.querySelector("#profile-status");
const connectButton = document.querySelector("#connect");
const disconnectButton = document.querySelector("#disconnect");
const connectionStatus = document.querySelector("#connection-status");
const downloadValue = document.querySelector("#download");
const uploadValue = document.querySelector("#upload");
const adapterPrepareButton =
  document.querySelector("#prepare-tun") ||
  document.querySelector("#prepare-wintun") ||
  document.querySelector("#prepare-utun");
const adapterStopButton =
  document.querySelector("#stop-tun") ||
  document.querySelector("#stop-wintun") ||
  document.querySelector("#stop-utun");

const prepareWintunButton = document.querySelector("#prepare-wintun");
const stopWintunButton = document.querySelector("#stop-wintun");
const wintunStatus = document.querySelector("#wintun-status");

let activeProfileJson = null;
let activeProfileName = "etuza-profile";

status.textContent = "Desktop shell ready · tunnel engine not connected";
server.textContent = "Not synced yet";

function nativeInvoke() {
  const invoke = window.__TAURI__?.core?.invoke;
  if (typeof invoke !== "function") {
    throw new Error("The native ETUZA command service is unavailable.");
  }
  return invoke;
}

const updateServersButton = document.querySelector("#update-servers");
const websiteServerPicker = document.querySelector("#website-server-picker");
const websiteServerStatus = document.querySelector("#website-server-status");
let websiteProfiles = [];
let websiteSyncBusy = false;
let tunnelConnected = false;
let tunnelBusy = false;
let cleanupWarning = false;
let statsTimer = null;

function setSelectedWebsiteServer() {
  const selected = websiteProfiles.find((profile) => profile.id === websiteServerPicker.value);
  if (!selected) {
    server.textContent = "No server selected";
    updateConnectionControls();
    return;
  }
  server.textContent = selected.name + " · " + selected.host + ":" + (selected.ssh_port || 22);
  updateConnectionControls();
}

async function syncWebsiteServers({ silent = false } = {}) {
  if (tunnelConnected || tunnelBusy || websiteSyncBusy) return;
  websiteSyncBusy = true;
  updateServersButton.disabled = true;
  updateServersButton.textContent = "UPDATING...";
  websiteServerStatus.textContent = "Connecting securely to ETUZA website...";
  try {
    const received = await nativeInvoke()("update_servers");
    websiteProfiles = Array.isArray(received) ? received : [];
    websiteServerPicker.replaceChildren();

    if (websiteProfiles.length === 0) {
      const empty = document.createElement("option");
      empty.value = "";
      empty.textContent = "No enabled compatible servers";
      websiteServerPicker.appendChild(empty);
      websiteServerPicker.disabled = true;
      server.textContent = "No enabled website server";
      websiteServerStatus.textContent =
        "Website responded successfully, but no enabled DNSTT + SSH or Slipstream + SSH profiles were found.";
      return;
    }

    for (const profile of websiteProfiles) {
      const option = document.createElement("option");
      option.value = profile.id;
      const tunnelLabel = profile.tunnel_type === "slipstream_ssh" ? "Slipstream + SSH" : "DNSTT + SSH";
      const paidLabel = profile.access_code_required ? " · ACCESS CODE" : "";
      option.textContent =
        profile.name + " · " + tunnelLabel + " · " + profile.host + ":" + (profile.ssh_port || 22) + paidLabel;
      websiteServerPicker.appendChild(option);
    }

    websiteServerPicker.disabled = false;
    websiteServerPicker.value = websiteProfiles[0].id;
    setSelectedWebsiteServer();
    websiteServerStatus.textContent =
      websiteProfiles.length + " enabled server profile(s) received from ETUZA website. Select one above.";
  } catch (error) {
    websiteServerStatus.textContent = "Server update failed: " + String(error);
    if (!silent) server.textContent = "Website sync failed";
  } finally {
    websiteSyncBusy = false;
    updateServersButton.textContent = "UPDATE SERVERS";
    updateConnectionControls();
  }
}

websiteServerPicker.addEventListener("change", setSelectedWebsiteServer);
updateServersButton.addEventListener("click", () => void syncWebsiteServers());
void syncWebsiteServers({ silent: true });

importButton.addEventListener("click", () => fileInput.click());

fileInput.addEventListener("change", async () => {
  const file = fileInput.files?.[0];
  if (!file) return;
  profileStatus.textContent = "Checking profile...";
  importButton.disabled = true;
  try {
    if (!file.name.toLowerCase().endsWith(".etuza")) {
      throw new Error("Choose an ETUZA .etuza profile file.");
    }
    if (file.size > 64 * 1024) {
      throw new Error("The ETUZA profile must be 64 KiB or smaller.");
    }
    const json = await file.text();
    activeProfileJson = await nativeInvoke()("import_etuza_profile", { json });
    activeProfileName = file.name.replace(/\.etuza$/i, "") || "etuza-profile";
    profileStatus.textContent = "Imported and saved locally: " + file.name;
    exportButton.disabled = false;
  } catch (error) {
    activeProfileJson = null;
    exportButton.disabled = true;
    profileStatus.textContent = "Import failed: " + String(error);
  } finally {
    importButton.disabled = false;
    fileInput.value = "";
  }
});

exportButton.addEventListener("click", () => {
  if (!activeProfileJson) return;
  const blob = new Blob([activeProfileJson], { type: "application/json;charset=utf-8" });
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = activeProfileName + ".etuza";
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  URL.revokeObjectURL(url);
});

prepareWintunButton.addEventListener("click", async () => {
  prepareWintunButton.disabled = true;
  wintunStatus.textContent = "Loading signed Wintun driver and preparing the TUN adapter...";
  try {
    const result = await nativeInvoke()("prepare_windows_tun", { mtu: 1400 });
    wintunStatus.textContent =
      result.adapter_name + " ready · interface #" + result.adapter_index +
      " · MTU " + result.mtu + " · Wintun driver " + result.driver_version +
      ". Packet session is ready; VPN routing and tunnel forwarding are not enabled.";
    stopWintunButton.dataset.ready = "true";
    stopWintunButton.dataset.ready = "true";
    stopWintunButton.disabled = false;
  } catch (error) {
    wintunStatus.textContent = "Wintun preparation failed: " + String(error);
  } finally {
    prepareWintunButton.disabled = false;
  }
});

stopWintunButton.addEventListener("click", async () => {
  stopWintunButton.disabled = true;
  try {
    const result = await nativeInvoke()("stop_windows_tun");
    wintunStatus.textContent = result;
    stopWintunButton.dataset.ready = "false";
  } catch (error) {
    wintunStatus.textContent = "Could not stop Wintun session: " + String(error);
    stopWintunButton.disabled = false;
  }
});


function updateConnectionControls() {
  const selected = websiteProfiles.some((profile) => profile.id === websiteServerPicker.value);
  connectButton.disabled = !selected || tunnelConnected || tunnelBusy || websiteSyncBusy || cleanupWarning;
  disconnectButton.disabled = !tunnelConnected || tunnelBusy;
  websiteServerPicker.disabled = websiteProfiles.length === 0 || tunnelConnected || tunnelBusy;
  updateServersButton.disabled = tunnelConnected || tunnelBusy || websiteSyncBusy;
  if (adapterPrepareButton) adapterPrepareButton.disabled = tunnelConnected || tunnelBusy;
  if (adapterStopButton) adapterStopButton.disabled = tunnelConnected || tunnelBusy || adapterStopButton.dataset.ready !== "true";
}

function formatBytes(value) {
  const bytes = Math.max(0, Number(value) || 0);
  if (bytes < 1024) return bytes + " B";
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KB";
  if (bytes < 1024 * 1024 * 1024) return (bytes / (1024 * 1024)).toFixed(1) + " MB";
  return (bytes / (1024 * 1024 * 1024)).toFixed(2) + " GB";
}

async function refreshTunnelStats() {
  if (!tunnelConnected) return;
  try {
    const stats = await nativeInvoke()("windows_tunnel_stats");
    if (!stats) return;
    downloadValue.textContent = formatBytes(stats.downloaded_bytes);
    uploadValue.textContent = formatBytes(stats.uploaded_bytes);
    connectionStatus.textContent =
      "TCP connections: " + (stats.tcp_connections || 0) +
      " · failures: " + (stats.tcp_failures || 0) +
      " · DNS queries: " + (stats.dns_queries || 0) +
      " · DNS failures: " + (stats.dns_failures || 0) +
      " · unsupported UDP: " + (stats.unsupported_udp_packets || 0);
  } catch (error) {
    connectionStatus.textContent = "Traffic counters unavailable: " + String(error);
  }
}

connectButton.addEventListener("click", async () => {
  if (tunnelConnected || tunnelBusy) return;
  const profileId = websiteServerPicker.value;
  if (!profileId) {
    connectionStatus.textContent = "Select an enabled server profile first.";
    return;
  }

  tunnelBusy = true;
  status.textContent = "Connecting · starting DNS tunnel, SSH and packet engine...";
  connectionStatus.textContent = "Validating server profile and starting the complete VPN data path...";
  updateConnectionControls();

  try {
    const result = await nativeInvoke()("connect_windows_tunnel", { profileId });
    tunnelConnected = true;
    cleanupWarning = false;
    status.textContent = "CONNECTED · ETUZA Tunnel Plus";
    connectionStatus.textContent = result;
    if (statsTimer) clearInterval(statsTimer);
    await refreshTunnelStats();
    statsTimer = setInterval(() => void refreshTunnelStats(), 1000);
  } catch (error) {
    tunnelConnected = false;
    status.textContent = "DISCONNECTED · connection failed";
    connectionStatus.textContent = "Connection failed: " + String(error);
  } finally {
    tunnelBusy = false;
    updateConnectionControls();
  }
});

disconnectButton.addEventListener("click", async () => {
  if (!tunnelConnected || tunnelBusy) return;
  tunnelBusy = true;
  status.textContent = "DISCONNECTING · stopping packet engine and restoring routes...";
  connectionStatus.textContent = "Stopping SSH and DNS transport, then restoring the original DNS and routes...";
  updateConnectionControls();

  try {
    const result = await nativeInvoke()("disconnect_windows_tunnel");
    tunnelConnected = false;
    cleanupWarning = false;
    status.textContent = "DISCONNECTED · ETUZA Tunnel Plus";
    connectionStatus.textContent = result;
    if (statsTimer) {
      clearInterval(statsTimer);
      statsTimer = null;
    }
    downloadValue.textContent = "0 B";
    uploadValue.textContent = "0 B";
    if (adapterStopButton) adapterStopButton.dataset.ready = "false";
  } catch (error) {
    // Native disconnect stops the data plane and closes the TUN even if one
    // host route/DNS restore command reports an error. Do not claim connected,
    // and block another connection until the host network is recovered.
    tunnelConnected = false;
    cleanupWarning = true;
    if (statsTimer) {
      clearInterval(statsTimer);
      statsTimer = null;
    }
    if (adapterStopButton) adapterStopButton.dataset.ready = "false";
    connectionStatus.textContent =
      "Transport stopped, but host route/DNS cleanup needs attention: " + String(error) +
      ". Restore the host network before reconnecting (a device restart may be needed).";
    status.textContent = "DISCONNECTED · ROUTE CLEANUP WARNING";
  } finally {
    tunnelBusy = false;
    updateConnectionControls();
  }
});

updateConnectionControls();
