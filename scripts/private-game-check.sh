#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d)
host_pid=
cleanup() {
  if [[ -n "$host_pid" ]]; then kill "$host_pid" 2>/dev/null || true; wait "$host_pid" 2>/dev/null || true; fi
  rm -rf "$dir"
}
trap cleanup EXIT
cd "$dir"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=test-ca -keyout ca.key -out ca.pem 2>/dev/null
for name in host infiltrator hacker; do
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$name" -keyout "$name.key" -out "$name.csr" 2>/dev/null
  if [[ "$name" == host ]]; then
    echo 'subjectAltName=IP:127.0.0.1' > extensions
    echo 'extendedKeyUsage=serverAuth' >> extensions
  else
    echo 'extendedKeyUsage=clientAuth' > extensions
  fi
  openssl x509 -req -in "$name.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 -extfile extensions -out "$name.pem" 2>/dev/null
done
export MIX_ENV=prod BURBLE_PROFILE=private-game BURBLE_GAME_HOST=127.0.0.1 BURBLE_GAME_BIND=127.0.0.1
export BURBLE_GAME_PORT=${BURBLE_GAME_TEST_PORT:-24981} BURBLE_GAME_CERT="$dir/host.pem" BURBLE_GAME_KEY="$dir/host.key" BURBLE_GAME_CLIENT_CA="$dir/ca.pem"
export PRIVATE_TEST_ENDPOINT="wss://127.0.0.1:$BURBLE_GAME_PORT/voice/websocket"
cd "$root/server"
# A restored crc dependency may cache a previous runner's absolute OTP path.
# Its makefile honours the explicitly selected toolchain's ERTS_INCLUDE_DIR.
export ERTS_INCLUDE_DIR
ERTS_INCLUDE_DIR=$(elixir -e 'IO.write(Path.join([to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}", "include"]))')
test -r "$ERTS_INCLUDE_DIR/erl_nif.h"
mix compile
mix burble.private_game "$dir/invites" fixture idaptik "infiltrator=$dir/infiltrator.pem" "hacker=$dir/hacker.pem" >"$dir/host.log" 2>&1 &
host_pid=$!
for ((i=0; i<120; i++)); do
  [[ -s "$dir/invites/hacker.json" && -s "$dir/invites/infiltrator.json" ]] && break
  if ! kill -0 "$host_pid" 2>/dev/null; then cat "$dir/host.log" >&2; exit 1; fi
  sleep 0.25
done
[[ -s "$dir/invites/infiltrator.json" ]]
# A credential-free client and a client trusting the wrong CA must both fail
# in TLS before Phoenix can see a ticket. HTTP 404 would prove a TLS session.
url="https://127.0.0.1:$BURBLE_GAME_PORT/"
if curl -sS --max-time 4 --cacert "$dir/ca.pem" "$url" -o /dev/null 2>/dev/null; then exit 1; fi
if curl -sS --max-time 4 --cert "$dir/hacker.pem" --key "$dir/hacker.key" "$url" -o /dev/null 2>/dev/null; then exit 1; fi
code=$(curl -sS --cert "$dir/hacker.pem" --key "$dir/hacker.key" --cacert "$dir/ca.pem" -o /dev/null -w '%{http_code}' "$url")
[[ "$code" == 404 ]]
cd "$root/client/rust"
cargo run --locked --features private-game --example private_game_conformance -- "$dir"
