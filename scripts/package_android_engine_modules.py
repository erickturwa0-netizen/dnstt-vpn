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
    "dnstt": {"label": "DNSTT", "library": "libgojni.so", "assets": (), "max_size": 64 * 1024 * 1024},
    "slipstream": {"label": "SLIPSTREAM", "library": "libetuza_slipstream.so", "assets": (), "max_size": 64 * 1024 * 1024},
    "xray": {"label": "XRAY", "library": "libgojni.so", "assets": ("geoip.dat", "geosite.dat"), "max_size": 180 * 1024 * 1024},
}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def sign(unsigned: Path, signed: Path, args):
    subprocess.run([
        "jarsigner", "-keystore", args.keystore,
        "-storepass:env", "ETUZA_KEYSTORE_PASSWORD",
        "-keypass:env", "ETUZA_KEY_PASSWORD",
        "-signedjar", str(signed), str(unsigned), args.alias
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

    payload, out = Path(args.payload_root), Path(args.output_dir)
    out.mkdir(parents=True, exist_ok=True)
    manifest_modules = {}
    with tempfile.TemporaryDirectory(prefix="etuza-engine-jars-") as temp:
        temp_root = Path(temp)
        for engine_id, spec in MODULES.items():
            label, library = spec["label"], spec["library"]
            module_root = temp_root / engine_id
            library_sources = {}
            for abi in ABIS:
                source = payload / engine_id / "lib" / abi / library
                if not source.is_file():
                    raise SystemExit(f"Missing {engine_id} shared library for {abi}: {source}")
                destination = module_root / "lib" / abi / library
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
                library_sources[abi] = source

            asset_metadata = []
            for filename in spec["assets"]:
                source = payload / engine_id / "assets" / filename
                if not source.is_file() or source.stat().st_size < 1024:
                    raise SystemExit(f"Missing or invalid {engine_id} data asset: {source}")
                destination = module_root / "assets" / filename
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
                asset_metadata.append({
                    "name": filename, "entry": f"assets/{filename}",
                    "sha256": sha256(source), "sizeBytes": source.stat().st_size,
                })

            (module_root / "engine.json").write_text(json.dumps({
                "schemaVersion": 1, "id": engine_id, "version": args.version,
                "versionCode": args.version_code, "library": library,
                "abis": list(ABIS), "assets": [item["name"] for item in asset_metadata],
            }, indent=2) + "\n", encoding="utf-8")

            unsigned = temp_root / f"{engine_id}-unsigned.jar"
            asset_name = f"ETUZA-ENGINE-{label}-v{args.version}.jar"
            signed = out / asset_name
            subprocess.run(["jar", "--create", "--file", str(unsigned), "-C", str(module_root), "."], check=True)
            sign(unsigned, signed, args)
            manifest_modules[engine_id] = {
                "assetName": asset_name,
                "sha256": sha256(signed),
                "librarySha256": sha256(library_sources["arm64-v8a"]),
                "librarySha256ByAbi": {abi: sha256(source) for abi, source in library_sources.items()},
                "sizeBytes": signed.stat().st_size,
                "maxSizeBytes": spec["max_size"],
                "library": library, "abis": list(ABIS), "assets": asset_metadata,
            }

        manifest = {"schemaVersion": 1, "version": args.version,
                    "versionCode": args.version_code, "modules": manifest_modules}
        manifest_dir = temp_root / "manifest"
        manifest_dir.mkdir()
        (manifest_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        unsigned_manifest = temp_root / "manifest-unsigned.jar"
        manifest_name = f"ETUZA-ENGINE-MANIFEST-v{args.version}.jar"
        signed_manifest = out / manifest_name
        subprocess.run(["jar", "--create", "--file", str(unsigned_manifest), "-C", str(manifest_dir), "manifest.json"], check=True)
        sign(unsigned_manifest, signed_manifest, args)

    print(json.dumps({"manifest": str(out / f"ETUZA-ENGINE-MANIFEST-v{args.version}.jar"),
                      "modules": manifest_modules}, indent=2))


if __name__ == "__main__":
    main()
