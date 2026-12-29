#!/usr/bin/env python3
"""Patch the pinned upstream Picoquic build script for macOS Bash 3.2."""
from pathlib import Path
import re
import sys

if len(sys.argv) != 2:
    raise SystemExit("usage: patch_picoquic_bash.py <slipstream-rust-source>")

root = Path(sys.argv[1])
script = root / "scripts/build_picoquic.sh"
if not script.is_file():
    raise SystemExit(f"Picoquic build script not found: {script}")

content = script.read_text(encoding="utf-8")
old = re.compile(
    r'case\s+"?\$\{CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD,,\}"?\s+in'
)
replacement = (
    'PICOQUIC_MINIMAL_BUILD="$(printf \'%s\' "$'
    + "{CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD:-}"
    + '" | tr \'[:upper:]\' \'[:lower:]\')"\n'
    '  case "$'
    + "{PICOQUIC_MINIMAL_BUILD}"
    + '" in'
)

content, changed = old.subn(replacement, content, count=1)
legacy = "$" + "{CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD,,}"
if changed == 0 and legacy in content:
    raise SystemExit("Unsupported Picoquic build script format; Bash 3.2 patch was not applied.")
if legacy in content:
    raise SystemExit("Bash 4 lowercase expansion remains in Picoquic build script.")

script.write_text(content, encoding="utf-8")
print(f"Patched Bash 3.2 compatibility in {script}")
