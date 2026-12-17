#!/usr/bin/env python3
"""Patch the pinned upstream Slipstream Rust client with a runtime keep-alive control pipe.

The Android bridge writes one line to the child's stdin:
    KEEPALIVE=400
    KEEPALIVE=5000
The update is applied to the live picoquic connection without restarting QUIC.
"""
from pathlib import Path
import sys


def replace_once(path: Path, old: str, new: str, label: str) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            f"{label}: expected exactly one upstream match in {path}, found {count}. "
            "Review the upstream source before changing this patch."
        )
    path.write_text(text.replace(old, new), encoding="utf-8")


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: apply_slipstream_keepalive_control.py <slipstream-source-dir>")
    root = Path(sys.argv[1]).resolve()

    cargo = root / "crates/slipstream-client/Cargo.toml"
    replace_once(
        cargo,
        'tokio = { version = "1.37", features = ["io-util", "macros", "net", "rt", "sync", "time"] }',
        'tokio = { version = "1.37", features = ["io-std", "io-util", "macros", "net", "rt", "sync", "time"] }',
        "Enable Tokio stdin for the Android runtime control pipe",
    )

    runtime = root / "crates/slipstream-client/src/runtime.rs"
    replace_once(
        runtime,
        "use tokio::sync::{mpsc, Notify};",
        "use tokio::io::{AsyncBufReadExt, BufReader};\nuse tokio::sync::{mpsc, watch, Notify};",
        "Import async stdin/watch support",
    )
    replace_once(
        runtime,
        "    let _state = state;\n\n    let mut reconnect_delay = Duration::from_millis(RECONNECT_SLEEP_MIN_MS);",
        """    let _state = state;

    // Android adjusts the QUIC keep-alive interval when the display turns on/off.
    // Read commands from stdin so picoquic can be updated live without reconnecting.
    let (keep_alive_tx, mut keep_alive_rx) = watch::channel(config.keep_alive_interval);
    tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Some(value) = line.trim().strip_prefix("KEEPALIVE=") else {
                continue;
            };
            match value.parse::<u16>() {
                Ok(interval) => {
                    if keep_alive_tx.send(interval as usize).is_err() {
                        break;
                    }
                }
                Err(error) => warn!("Ignoring invalid runtime keep-alive command {:?}: {}", line, error),
            }
        }
    });
    let mut keep_alive_control_open = true;

    let mut reconnect_delay = Duration::from_millis(RECONNECT_SLEEP_MIN_MS);""",
        "Create live keep-alive control reader",
    )
    replace_once(
        runtime,
        """            if config.keep_alive_interval > 0 {
                picoquic_enable_keep_alive(cnx, config.keep_alive_interval as u64 * 1000);
            } else {
                picoquic_disable_keep_alive(cnx);
            }""",
        """            let initial_keep_alive_interval = *keep_alive_rx.borrow();
            if initial_keep_alive_interval > 0 {
                picoquic_enable_keep_alive(cnx, initial_keep_alive_interval as u64 * 1000);
            } else {
                picoquic_disable_keep_alive(cnx);
            }""",
        "Use current keep-alive setting after each QUIC connect",
    )
    replace_once(
        runtime,
        """                command = command_rx.recv() => {
                    if let Some(command) = command {
                        handle_command(cnx, state_ptr, command);
                    }
                }
                _ = data_notify.notified() => {}""",
        """                command = command_rx.recv() => {
                    if let Some(command) = command {
                        handle_command(cnx, state_ptr, command);
                    }
                }
                keep_alive_update = keep_alive_rx.changed(), if keep_alive_control_open => {
                    if keep_alive_update.is_err() {
                        keep_alive_control_open = false;
                    } else {
                        let interval = *keep_alive_rx.borrow_and_update();
                        unsafe {
                            if interval > 0 {
                                picoquic_enable_keep_alive(cnx, interval as u64 * 1000);
                            } else {
                                picoquic_disable_keep_alive(cnx);
                            }
                        }
                        info!("QUIC keep-alive interval updated live to {} ms", interval);
                    }
                }
                _ = data_notify.notified() => {}""",
        "Apply live keep-alive changes inside the QUIC event loop",
    )

    print("Applied ETUZA live QUIC keep-alive control patch to Slipstream client.")


if __name__ == "__main__":
    main()
