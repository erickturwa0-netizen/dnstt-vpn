#!/usr/bin/env python3
"""Package and JAR-sign on-demand engine modules with the ETUZA APK key."""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ABIS = ("armeabi-v7a", "arm64-v8a", "x86_64")
MODULES = {
    "dnstt": ("DNSTT", "libgojni.so"),
    "slipstream": ("SLIPSTREAM", "libetuza_slipstream.so"),
}

def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

def sign(unsigned: Path, signed: Path, args):
    subprocess.run([
        "jarsigner",
        "-keystore", args.keystore,
        "-storepass:env", "ETUZA_KEYSTORE_PASSWORD",
        "-keypass:env", "ETUZA_KEY_PASSWORD",
        "-signedjar", str(signed),
        str(unsigned), args.alias
    ], check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    subprocess.run(["jarsigner", "-verify", "-verbose", str(signed)], check=True,
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True)
    parser.add_argument("--version-code", required=True, type=int)
    parser.add_argument("--payload-root", required=True)
    parser.add_argument("--output-dir", required=True)
    parser.add_argument("--keystore", required=True)
    parser.add_argument("--alias", required=True)
    args = parser.parse_args()

    if not os.environ.get("ETUZA_KEYSTORE_PASSWORD") or not os.environ.get("ETUZA_KEY_PASSWORD"):
        raise SystemExit("ETUZA JAR-signing passwords are missing from the workflow environment.")
    payload = Path(args.payload_root)
    out = Path(args.output_dir)
    out.mkdir(parents=True, exist_ok=True)
    manifest_modules = {}

    with tempfile.TemporaryDirectory(prefix="etuza-engine-jars-") as temp:
        temp_root = Path(temp)
        for engine_id, (label, library) in MODULES.items():
            module_root = temp_root / engine_id
            for abi in ABIS:
                source = payload / engine_id / "lib" / abi / library
                if not source.is_file():
                    raise SystemExit(f"Missing {engine_id} shared library for {abi}: {source}")
                destination = module_root / "lib" / abi / library
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
            (module_root / "engine.json").write_text(json.dumps({
                "schemaVersion": 1,
                "id": engine_id,
                "version": args.version,
                "versionCode": args.version_code,
                "library": library,
                "abis": list(ABIS),
            }, indent=2) + "\n", encoding="utf-8")

            unsigned = temp_root / f"{engine_id}-unsigned.jar"
            asset_name = f"ETUZA-ENGINE-{label}-v{args.version}.jar"
            signed = out / asset_name
            subprocess.run(["jar", "--create", "--file", str(unsigned), "-C", str(module_root), "."], check=True)
            sign(unsigned, signed, args)
            manifest_modules[engine_id] = {
                "assetName": asset_name,
                "sha256": sha256(signed),
                "librarySha256": sha256(source),
                "sizeBytes": signed.stat().st_size,
                "maxSizeBytes": 64 * 1024 * 1024,
                "library": library,
                "abis": list(ABIS),
            }

        manifest = {
            "schemaVersion": 1,
            "version": args.version,
            "versionCode": args.version_code,
            "modules": manifest_modules,
        }
        manifest_dir = temp_root / "manifest"
        manifest_dir.mkdir()
        (manifest_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        unsigned_manifest = temp_root / "manifest-unsigned.jar"
        manifest_name = f"ETUZA-ENGINE-MANIFEST-v{args.version}.jar"
        signed_manifest = out / manifest_name
        subprocess.run(["jar", "--create", "--file", str(unsigned_manifest), "-C", str(manifest_dir), "manifest.json"], check=True)
        sign(unsigned_manifest, signed_manifest, args)

    print(json.dumps({
        "manifest": str(out / f"ETUZA-ENGINE-MANIFEST-v{args.version}.jar"),
        "modules": manifest_modules,
    }, indent=2))

if __name__ == "__main__":
    main()
