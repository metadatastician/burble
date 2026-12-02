#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Two independent processes per trial. Each writer exits before the reader opens the file.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/../server/session-journal" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$root"
cargo build --locked --release --example recovery_bench
bin="${CARGO_TARGET_DIR:-target}/release/examples/recovery_bench"
for trial in 1 2 3; do
  for mode in write read; do
    "$bin" "$mode" "$tmp/redb-$trial"
    elixir examples/disk_log_bench.exs "$mode" "$tmp/log-$trial"
  done
done
