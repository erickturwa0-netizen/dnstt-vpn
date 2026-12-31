#!/usr/bin/env python3
"""Correctly scope the live keep-alive value outside Slipstream's unsafe FFI block."""
import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("usage: fix_slipstream_runtime_scope.py <slipstream-source-dir>")
runtime = Path(sys.argv[1]) / "crates/slipstream-client/src/runtime.rs"
text = runtime.read_text(encoding="utf-8")
old = """        unsafe {
            let initial_keep_alive_interval = live_keep_alive.load(Ordering::SeqCst);
            if initial_keep_alive_interval > 0 {
                picoquic_enable_keep_alive(cnx, initial_keep_alive_interval as u64 * 1000);
            } else {
                picoquic_disable_keep_alive(cnx);
            }
        }"""
new = """        let initial_keep_alive_interval = live_keep_alive.load(Ordering::SeqCst);
        unsafe {
            if initial_keep_alive_interval > 0 {
                picoquic_enable_keep_alive(cnx, initial_keep_alive_interval as u64 * 1000);
            } else {
                picoquic_disable_keep_alive(cnx);
            }
        }"""
if text.count(old) != 1:
    raise SystemExit(f"Expected one keep-alive FFI block to fix, found {text.count(old)}")
runtime.write_text(text.replace(old, new, 1), encoding="utf-8")
print("Slipstream keep-alive value scope verified.")
