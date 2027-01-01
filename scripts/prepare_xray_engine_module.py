#!/usr/bin/env python3
"""Merge AndroidLibXrayLite bindings and stage its signed on-demand Xray payload."""
import argparse
import io
import subprocess
import zipfile
from pathlib import Path

ABIS = ("armeabi-v7a", "arm64-v8a", "x86_64")
REQUIRED_ASSETS = ("geoip.dat", "geosite.dat")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--aar", required=True)
    parser.add_argument("--dnstt-classes", required=True)
    parser.add_argument("--classes-output", required=True)
    parser.add_argument("--payload-output", required=True)
    args = parser.parse_args()
    aar, dnstt_classes = Path(args.aar), Path(args.dnstt_classes)
    classes_output, payload = Path(args.classes_output), Path(args.payload_output)
    if not aar.is_file() or not dnstt_classes.is_file():
        raise SystemExit("The Xray AAR and prepared DNSTT classes.jar are both required.")

    classes_output.parent.mkdir(parents=True, exist_ok=True)
    xray_root = payload / "xray"
    (xray_root / "assets").mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(aar) as library:
        names = set(library.namelist())
        if "classes.jar" not in names:
            raise SystemExit("AndroidLibXrayLite AAR is missing classes.jar.")
        xray_classes = library.read("classes.jar")
        for abi in ABIS:
            entry = f"jni/{abi}/libgojni.so"
            if entry not in names:
                raise SystemExit(f"AndroidLibXrayLite AAR is missing {entry}.")
            destination = xray_root / "lib" / abi / "libgojni.so"
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(library.read(entry))
            subprocess.run(["readelf", "-h", str(destination)], check=True, stdout=subprocess.PIPE, text=True)
        for filename in REQUIRED_ASSETS:
            entry = f"assets/{filename}"
            if entry not in names:
                raise SystemExit(f"AndroidLibXrayLite AAR is missing embedded asset {filename}.")
            destination = xray_root / "assets" / filename
            destination.write_bytes(library.read(entry))
            if destination.stat().st_size < 1024:
                raise SystemExit(f"Xray data asset is unexpectedly small: {filename}")

    merged = {}
    with zipfile.ZipFile(dnstt_classes) as base:
        for name in base.namelist():
            merged[name] = base.read(name)
    with zipfile.ZipFile(io.BytesIO(xray_classes)) as xray:
        for name in xray.namelist():
            if name.upper().startswith("META-INF/") and name.upper().endswith((".SF", ".RSA", ".DSA")):
                continue
            data = xray.read(name)
            if name == "go/Seq.class":
                continue
            if name in merged and merged[name] != data:
                raise SystemExit(f"gomobile wrapper collision for {name}; rebuild both engines with the same gomobile version.")
            merged.setdefault(name, data)

    with zipfile.ZipFile(classes_output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as output:
        for name, data in sorted(merged.items()):
            output.writestr(name, data)
    with zipfile.ZipFile(classes_output) as combined:
        names = set(combined.namelist())
        required = ("go/Seq.class", "mobile/Mobile.class", "libv2ray/Libv2ray.class",
                    "libv2ray/CoreController.class", "libv2ray/CoreCallbackHandler.class")
        missing = [name for name in required if name not in names]
        if missing:
            raise SystemExit("Merged gomobile JAR is missing classes: " + ", ".join(missing))
    print("Prepared Xray payload for ARMv7, ARM64 and x86_64; merged DNSTT/Xray Java bindings.")


if __name__ == "__main__":
    main()
