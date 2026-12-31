#!/usr/bin/env python3
"""Extract Go Mobile's classes and native DNSTT library for on-demand loading."""
import argparse
import glob
import os
import shutil
import subprocess
from pathlib import Path
import zipfile

ABIS = ("armeabi-v7a", "arm64-v8a", "x86_64")

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--aar", required=True)
    parser.add_argument("--classes-output", required=True)
    parser.add_argument("--payload-output", required=True)
    args = parser.parse_args()
    aar = Path(args.aar)
    classes_out = Path(args.classes_output)
    payload = Path(args.payload_output)
    classes_out.parent.mkdir(parents=True, exist_ok=True)
    payload.mkdir(parents=True, exist_ok=True)
    if not aar.is_file():
        raise SystemExit(f"DNSTT AAR does not exist: {aar}")

    with zipfile.ZipFile(aar) as archive:
        classes_out.write_bytes(archive.read("classes.jar"))
        for abi in ABIS:
            entry = f"jni/{abi}/libgojni.so"
            destination = payload / "dnstt" / "lib" / abi / "libgojni.so"
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(archive.read(entry))
            subprocess.run(["readelf", "-h", str(destination)], check=True, stdout=subprocess.PIPE, text=True)

    gomodcache = subprocess.check_output(["go", "env", "GOMODCACHE"], text=True).strip()
    version = os.environ.get("GO_MOBILE_VERSION", "")
    candidates = []
    if version:
        candidates = glob.glob(str(Path(gomodcache) / "golang.org" / "x" / f"mobile@{version}" / "bind" / "java" / "Seq.java"))
    if not candidates:
        candidates = glob.glob(str(Path(gomodcache) / "golang.org" / "x" / "mobile@*" / "bind" / "java" / "Seq.java"))
    if not candidates:
        raise SystemExit("Go Mobile Seq.java template was not found in the module cache.")

    template = Path(candidates[0]).read_text(encoding="utf-8")
    load_line = 'System.loadLibrary("gojni");'
    if template.count(load_line) != 1:
        raise SystemExit("Go Mobile Seq.java loader changed; review before patching.")
    patched = template.replace(load_line, "// ETUZA loads the signed gojni engine module by absolute path before Go bindings are used.")
    temp_root = Path(os.environ.get("RUNNER_TEMP", "/tmp")) / "etuza-dnstt-seq"
    if temp_root.exists():
        shutil.rmtree(temp_root)
    temp_root.mkdir(parents=True)
    java_file = temp_root / "Seq.java"
    java_file.write_text(patched, encoding="utf-8")
    classes_dir = temp_root / "classes"
    classes_dir.mkdir()

    android_home = Path(os.environ["ANDROID_HOME"])
    android_jars = sorted(
        (android_home / "platforms").glob("android-*/android.jar"),
        key=lambda item: int(item.parent.name.split("-", 1)[1]) if item.parent.name.split("-", 1)[1].isdigit() else 0
    )
    if not android_jars:
        raise SystemExit("Android SDK android.jar was not found.")
    subprocess.run([
        "javac", "-source", "8", "-target", "8",
        "-classpath", f"{classes_out}:{android_jars[-1]}",
        "-d", str(classes_dir), str(java_file)
    ], check=True)
    subprocess.run(["jar", "uf", str(classes_out), "-C", str(classes_dir), "go"], check=True)
    javap = subprocess.check_output(["javap", "-classpath", str(classes_out), "-c", "-p", "go.Seq"], text=True)
    if "loadLibrary" in javap:
        raise SystemExit("Go Mobile Seq class still attempts to auto-load libgojni before ETUZA verifies the module.")
    print("Prepared Go Mobile classes and all three DNSTT native payload ABIs.")

if __name__ == "__main__":
    main()
