const status = document.querySelector("#status");
const server = document.querySelector("#server");
const fileInput = document.querySelector("#etuza-file");
const importButton = document.querySelector("#import-etuza");
const exportButton = document.querySelector("#export-etuza");
const profileStatus = document.querySelector("#profile-status");
const prepareUtunButton = document.querySelector("#prepare-utun");
const stopUtunButton = document.querySelector("#stop-utun");
const utunStatus = document.querySelector("#utun-status");

let activeProfileJson = null;
let activeProfileName = "etuza-profile";

status.textContent = "macOS desktop shell ready · tunnel engine not connected";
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

prepareUtunButton.addEventListener("click", async () => {
  prepareUtunButton.disabled = true;
  utunStatus.textContent = "Requesting a macOS utun packet interface...";
  try {
    const result = await nativeInvoke()("prepare_macos_tun", { mtu: 1400 });
    utunStatus.textContent =
      result.interface_name + " ready · MTU " + result.mtu +
      ". Packet interface is ready; VPN routing and tunnel forwarding are not enabled.";
    stopUtunButton.disabled = false;
  } catch (error) {
    utunStatus.textContent = "Could not prepare macOS utun: " + String(error);
  } finally {
    prepareUtunButton.disabled = false;
  }
});

stopUtunButton.addEventListener("click", async () => {
  stopUtunButton.disabled = true;
  try {
    const result = await nativeInvoke()("stop_macos_tun");
    utunStatus.textContent = result;
  } catch (error) {
    utunStatus.textContent = "Could not stop macOS utun: " + String(error);
    stopUtunButton.disabled = false;
  }
});
