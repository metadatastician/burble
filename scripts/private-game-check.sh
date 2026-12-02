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
bash "$root/scripts/private-game-host.sh" prepare
bash "$root/scripts/private-game-host.sh" serve "$dir/invites" fixture idaptik "infiltrator=$dir/infiltrator.pem" "hacker=$dir/hacker.pem" >"$dir/host.log" 2>&1 &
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

# A journal restart reissues admission credentials against the same certified
# roster. Keep the CA, endpoint and database fixed across the process kill.
kill "$host_pid"; wait "$host_pid" || true
host_pid=
export BURBLE_GAME_JOURNAL_DIR="$dir/journal"
mkdir -m 700 "$BURBLE_GAME_JOURNAL_DIR"
export PRIVATE_TEST_ENDPOINT="wss://127.0.0.1:$BURBLE_GAME_PORT/session/websocket"
bash "$root/scripts/private-game-host.sh" prepare
for generation in first recovered generic; do
  mode=serve
  if [[ $generation == recovered ]]; then mode=resume; fi
  audience=idaptik; first=infiltrator; second=hacker
  if [[ $generation == generic ]]; then
    audience=document-review; first=editor; second=reader
    export BURBLE_GAME_JOURNAL_DIR="$dir/review-journal"
    mkdir -m700 "$BURBLE_GAME_JOURNAL_DIR"
  fi
  bash "$root/scripts/private-game-host.sh" "$mode" "$dir/$generation" fixture "$audience" \
    "$first=$dir/infiltrator.pem" "$second=$dir/hacker.pem" >"$dir/host.log" 2>&1 &
  host_pid=$!
  for ((i=0; i<120; i++)); do
    [[ -s "$dir/$generation/$second.json" && -s "$dir/$generation/$first.json" ]] && break
    if ! kill -0 "$host_pid" 2>/dev/null; then cat "$dir/host.log" >&2; exit 1; fi
    sleep 0.25
  done
  [[ -s "$dir/$generation/$second.json" && -s "$dir/$generation/$first.json" ]]
  cargo run --locked --features private-game --example session_conformance -- "$dir" "$generation"
  if [[ $generation == first ]]; then
    # The database process also refuses a second independent writer.
    if "$root/server/priv/burble-session-journal" "$BURBLE_GAME_JOURNAL_DIR/session.redb" </dev/null >"$dir/other.log" 2>&1; then
      echo "Another process opened the active journal for writing" >&2; exit 1
    fi
    kill -KILL "$host_pid"; wait "$host_pid" || true; host_pid=
  elif [[ $generation == recovered ]]; then
    kill "$host_pid"; wait "$host_pid" || true; host_pid=
    if bash "$root/scripts/private-game-host.sh" resume "$dir/wrong-roster" fixture idaptik \
      "infiltrator=$dir/hacker.pem" "hacker=$dir/infiltrator.pem" >"$dir/mismatch.log" 2>&1; then
      echo "Journal resumed with different participants" >&2; exit 1
    fi
    grep -q journal_roster_or_session_mismatch "$dir/mismatch.log"
  fi
done
