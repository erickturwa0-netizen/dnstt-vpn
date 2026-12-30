#!/usr/bin/env python3
"""Patch the pinned upstream Picoquic build script for Bash 3.2 and Apple cross-targets."""
from pathlib import Path
import sys

if len(sys.argv) != 2:
    raise SystemExit("usage: patch_picoquic_bash.py <slipstream-rust-source>")

root = Path(sys.argv[1])
script = root / "scripts/build_picoquic.sh"
if not script.is_file():
    raise SystemExit(f"Picoquic build script not found: {script}")

content = script.read_text(encoding="utf-8")

# macOS GitHub runners still invoke Bash 3.2. Normalize the Cargo feature
# once, then replace every Bash 4-only lowercase expansion (both if and case).
legacy = "${CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD,,}"
if legacy in content:
    assignment = 'PICOQUIC_MINIMAL_BUILD="$(printf \'%s\' "${CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD:-}" | tr \'[:upper:]\' \'[:lower:]\')"'
    anchor = 'FETCH_PTLS="${PICOQUIC_FETCH_PTLS:-ON}"\n'
    if assignment not in content:
        if anchor not in content:
            raise SystemExit("Unsupported upstream Picoquic feature setup; cannot normalize Bash 3.2 input.")
        content = content.replace(anchor, anchor + assignment + "\n", 1)
    content = content.replace(legacy, "${PICOQUIC_MINIMAL_BUILD}")
if legacy in content:
    raise SystemExit("Bash 4 lowercase expansion remains in Picoquic build script.")



# Make the cloned upstream CMake build use Cargo's exact Apple SDK/architecture.
apple_marker = "# ETUZA_APPLE_TARGET_CMAKE"
if apple_marker not in content:
    upstream_anchor = """CMAKE_ARGS=(
  "-DCMAKE_BUILD_TYPE=${BUILD_TYPE}"
  "-DPICOQUIC_FETCH_PTLS=${FETCH_PTLS}"
  "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
  "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"
)
"""
    apple_target_block = r'''# ETUZA_APPLE_TARGET_CMAKE
APPLE_TARGET="${PICOQUIC_TARGET:-${TARGET:-}}"
if [[ "${APPLE_TARGET}" == *apple-ios* ]]; then
  if [[ "${APPLE_TARGET}" == *sim* ]]; then
    APPLE_SDK="iphonesimulator"
  else
    APPLE_SDK="iphoneos"
  fi
  APPLE_SDKROOT="$(xcrun --sdk "${APPLE_SDK}" --show-sdk-path)"
  APPLE_CLANG="$(xcrun --sdk "${APPLE_SDK}" --find clang)"
  APPLE_CLANGXX="$(xcrun --sdk "${APPLE_SDK}" --find clang++)"
  APPLE_AR="$(xcrun --sdk "${APPLE_SDK}" --find ar)"
  CMAKE_ARGS+=(
    "-DCMAKE_SYSTEM_NAME=iOS"
    "-DCMAKE_OSX_SYSROOT=${APPLE_SDKROOT}"
    "-DCMAKE_OSX_ARCHITECTURES=arm64"
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=16.0"
    "-DCMAKE_C_COMPILER=${APPLE_CLANG}"
    "-DCMAKE_CXX_COMPILER=${APPLE_CLANGXX}"
    "-DCMAKE_AR=${APPLE_AR}"
    "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY"
  )
elif [[ "${APPLE_TARGET}" == *apple-darwin* ]]; then
  case "${APPLE_TARGET}" in
    *aarch64*) APPLE_ARCH="arm64" ;;
    *x86_64*) APPLE_ARCH="x86_64" ;;
    *) echo "Unsupported macOS architecture in Cargo target: ${APPLE_TARGET}" >&2; exit 1 ;;
  esac
  CMAKE_ARGS+=(
    "-DCMAKE_OSX_ARCHITECTURES=${APPLE_ARCH}"
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-11.0}"
  )
fi

'''
    if upstream_anchor not in content:
        raise SystemExit("Unsupported upstream Picoquic CMake argument layout.")
    content = content.replace(upstream_anchor, upstream_anchor + apple_target_block, 1)

script.write_text(content, encoding="utf-8")
print(f"Patched Bash 3.2 compatibility in {script}")
