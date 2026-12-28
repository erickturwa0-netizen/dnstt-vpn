const status = document.querySelector("#status");
const server = document.querySelector("#server");
const fileInput = document.querySelector("#etuza-file");
const importButton = document.querySelector("#import-etuza");
const exportButton = document.querySelector("#export-etuza");
const profileStatus = document.querySelector("#profile-status");

let activeProfileJson = null;
let activeProfileName = "etuza-profile";

status.textContent = "Desktop shell ready · tunnel engine not connected";
server.textContent = "Waiting for website profile integration";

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
    const invoke = window.__TAURI__?.core?.invoke;
    if (typeof invoke !== "function") {
      throw new Error("The native ETUZA profile importer is unavailable.");
    }
    activeProfileJson = await invoke("import_etuza_profile", { json });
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
