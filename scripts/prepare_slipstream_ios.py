#!/usr/bin/env python3
"""Prepare the pinned upstream Slipstream client for in-process iOS use."""
from pathlib import Path
import sys

if len(sys.argv) != 2:
    raise SystemExit("usage: prepare_slipstream_ios.py <slipstream-rust-source>")
root = Path(sys.argv[1])
client = root / "crates/slipstream-client/src"

# macOS runners use Bash 3.2, which does not support the Bash 4 ${var,,} lowercase expansion.
# Patch the pinned Picoquic build helper to normalize the Cargo feature via POSIX tr.
build_script = root / "scripts/build_picoquic.sh"
build_text = build_script.read_text(encoding="utf-8")
old_feature_case = 'case "${CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD,,}" in'
new_feature_case = (
    'PICOQUIC_MINIMAL_BUILD="$(printf \'%s\' "${CARGO_FEATURE_PICOQUIC_MINIMAL_BUILD:-}" '
    '| tr \'[:upper:]\' \'[:lower:]\')"\n'
    '  case "${PICOQUIC_MINIMAL_BUILD}" in'
)
if old_feature_case in build_text:
    build_text = build_text.replace(old_feature_case, new_feature_case)
elif 'case "${PICOQUIC_MINIMAL_BUILD}" in' not in build_text:
    raise SystemExit("Pinned Picoquic script changed; cannot apply Bash 3.2 compatibility patch.")
build_script.write_text(build_text, encoding="utf-8")

# Expose the binary crate's modules as a linkable Rust library.
lib_rs = """pub mod dns;
pub mod error;
pub mod pacing;
pub mod pinning;
pub mod runtime;
pub mod streams;

pub use runtime::{run_client, run_client_with_shutdown};
"""
(client / "lib.rs").write_text(lib_rs, encoding="utf-8")

# Make the TCP acceptor terminate when the in-process QUIC transport stops.
path = client / "streams/acceptor.rs"
text = path.read_text(encoding="utf-8")
text = text.replace(
    "use tokio::sync::{mpsc, Notify};",
    "use tokio::sync::{mpsc, watch, Notify};",
)
text = text.replace(
    "pub(crate) struct ClientAcceptor {\n    limiter: Arc<AcceptorLimiter>,\n}",
    "pub(crate) struct ClientAcceptor {\n    limiter: Arc<AcceptorLimiter>,\n    stop_tx: watch::Sender<bool>,\n}",
)
text = text.replace(
    "        Self {\n            limiter: Arc::new(AcceptorLimiter::new(limit)),\n        }",
    "        let (stop_tx, _) = watch::channel(false);\n        Self {\n            limiter: Arc::new(AcceptorLimiter::new(limit)),\n            stop_tx,\n        }",
)
text = text.replace(
    "        TcpAcceptor::new(listener, command_tx, Arc::clone(&self.limiter)).spawn();",
    "        TcpAcceptor::new(listener, command_tx, Arc::clone(&self.limiter), self.stop_tx.subscribe()).spawn();",
)
text = text.replace(
    "    pub(crate) fn reset(&self) {\n        self.limiter.reset();\n    }",
    "    pub(crate) fn reset(&self) {\n        self.limiter.reset();\n    }\n\n    pub(crate) fn stop(&self) {\n        let _ = self.stop_tx.send(true);\n        self.limiter.notify.notify_waiters();\n    }",
)
text = text.replace(
    "    gate: AcceptorGate,\n}",
    "    gate: AcceptorGate,\n    stop_rx: watch::Receiver<bool>,\n}",
)
text = text.replace(
    "        acceptor_backpressure: Arc<AcceptorLimiter>,\n    ) -> Self {",
    "        acceptor_backpressure: Arc<AcceptorLimiter>,\n        stop_rx: watch::Receiver<bool>,\n    ) -> Self {",
)
text = text.replace(
    "            gate: AcceptorGate::new(acceptor_backpressure),\n        }",
    "            gate: AcceptorGate::new(acceptor_backpressure),\n            stop_rx,\n        }",
)
text = text.replace(
    "    async fn run(self) {\n        loop {\n            if !self\n                .gate\n                .accept_and_dispatch(&self.listener, &self.command_tx)\n                .await\n            {\n                break;\n            }\n        }\n    }",
    "    async fn run(mut self) {\n        loop {\n            tokio::select! {\n                changed = self.stop_rx.changed() => {\n                    if changed.is_err() || *self.stop_rx.borrow() {\n                        break;\n                    }\n                }\n                keep_running = self.gate.accept_and_dispatch(&self.listener, &self.command_tx) => {\n                    if !keep_running { break; }\n                }\n            }\n        }\n    }",
)
if "stop_tx" not in text or "stop_rx.changed()" not in text:
    raise SystemExit("Could not patch Slipstream TCP acceptor shutdown.")
path.write_text(text, encoding="utf-8")

# Add a close method so the runtime can also stop its background acceptor.
path = client / "streams/state.rs"
text = path.read_text(encoding="utf-8")
needle = "    pub(crate) fn is_ready(&self) -> bool {"
if needle not in text:
    raise SystemExit("ClientState::is_ready anchor not found.")
text = text.replace(
    needle,
    "    pub(crate) fn request_close(&mut self) {\n        self.closing = true;\n        self.acceptor.stop();\n    }\n\n" + needle,
)
path.write_text(text, encoding="utf-8")

# Expose a cancellable client runtime with a readiness signal for the iOS host.
path = client / "runtime.rs"
text = path.read_text(encoding="utf-8")
text = text.replace(
    "use tokio::sync::{mpsc, Notify};",
    "use tokio::sync::{mpsc, oneshot, watch, Notify};",
)
needle = "pub async fn run_client(config: &ClientConfig<'_>) -> Result<i32, ClientError> {"
replacement = """pub async fn run_client(config: &ClientConfig<'_>) -> Result<i32, ClientError> {
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let (ready_tx, _ready_rx) = oneshot::channel();
    let result = run_client_with_shutdown(config, shutdown_rx, ready_tx).await;
    drop(shutdown_tx);
    result
}

pub async fn run_client_with_shutdown(
    config: &ClientConfig<'_>,
    mut shutdown_rx: watch::Receiver<bool>,
    ready_tx: oneshot::Sender<()>,
) -> Result<i32, ClientError> {
"""
if needle not in text:
    raise SystemExit("run_client function anchor not found.")
text = text.replace(needle, replacement)
text = text.replace(
    "    let mut reconnect_delay = Duration::from_millis(RECONNECT_SLEEP_MIN_MS);",
    "    let mut reconnect_delay = Duration::from_millis(RECONNECT_SLEEP_MIN_MS);\n    let mut ready_tx = Some(ready_tx);",
)
text = text.replace(
    "            let ready = unsafe { (*state_ptr).is_ready() };\n            if ready {",
    "            let ready = unsafe { (*state_ptr).is_ready() };\n            if ready {\n                if let Some(sender) = ready_tx.take() {\n                    let _ = sender.send(());\n                }",
)
needle = "            tokio::select! {\n                command = command_rx.recv() => {"
replacement = """            tokio::select! {
                changed = shutdown_rx.changed() => {
                    if changed.is_err() || *shutdown_rx.borrow() {
                        unsafe { (*state_ptr).request_close(); }
                        return Ok(0);
                    }
                }
                command = command_rx.recv() => {"""
if needle not in text:
    raise SystemExit("runtime select! anchor not found.")
text = text.replace(needle, replacement)
path.write_text(text, encoding="utf-8")
