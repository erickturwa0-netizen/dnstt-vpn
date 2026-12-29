const status = document.querySelector("#status");
const server = document.querySelector("#server");
const fileInput = document.querySelector("#etuza-file");
const importButton = document.querySelector("#import-etuza");
const exportButton = document.querySelector("#export-etuza");
const profileStatus = document.querySelector("#profile-status");
const prepareTunButton = document.querySelector("#prepare-tun");
const stopTunButton = document.querySelector("#stop-tun");
const tunStatus = document.querySelector("#tun-status");

let activeProfileJson = null;
let activeProfileName = "etuza-profile";

status.textContent = "Linux desktop ready · tunnel engine not connected";
server.textContent = "Waiting for website profile integration";

function nativeInvoke() {
  const invoke = window.__TAURI__?.core?.invoke;
  if (typeof invoke !== "function") {
    throw new Error("The native ETUZA command service is unavailable.");
  }
  return invoke;
}

importButton.addEventListener("click", () => fileInput.click());

fileInput.addEventListener("change", async () => {
  const file = fileInput.files?.[0];
  if (!file) return;
  profileStatus.textContent = "Checking profile...";
  importButton.disabled = true;
  try {
    if (!file.name.toLowerCase().endsWith(".etuza") || file.size > 64 * 1024) {
      throw new Error("Choose an ETUZA .etuza profile of 64 KiB or smaller.");
    }
    activeProfileJson = await nativeInvoke()("import_etuza_profile", { json: await file.text() });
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

prepareTunButton.addEventListener("click", async () => {
  prepareTunButton.disabled = true;
  tunStatus.textContent = "Creating the L3 etuza0 interface...";
  try {
    const result = await nativeInvoke()("prepare_linux_tun", { mtu: 1400 });
    tunStatus.textContent =
      result.interface_name + " ready · interface #" + result.interface_index +
      " · MTU " + result.mtu +
      ". Packet session is ready; VPN routing and tunnel forwarding are not enabled.";
    stopTunButton.disabled = false;
  } catch (error) {
    tunStatus.textContent = "Linux TUN preparation failed: " + String(error);
  } finally {
    prepareTunButton.disabled = false;
  }
});

stopTunButton.addEventListener("click", async () => {
  stopTunButton.disabled = true;
  try {
    tunStatus.textContent = await nativeInvoke()("stop_linux_tun");
  } catch (error) {
    tunStatus.textContent = "Could not stop Linux TUN: " + String(error);
  }
});
