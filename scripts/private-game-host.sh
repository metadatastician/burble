#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Operator interface for the production private game host.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../server"
export MIX_ENV=prod BURBLE_PROFILE=private-game
case "${1:-}" in
  prepare)
    # crc may have cached an absolute include path from another build host.
    export ERTS_INCLUDE_DIR
    ERTS_INCLUDE_DIR=$(elixir -e 'IO.write(Path.join([to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}", "include"]))')
    [[ -r "$ERTS_INCLUDE_DIR/erl_nif.h" ]]
    if [[ -n ${BURBLE_GAME_JOURNAL_DIR:-} ]]; then
      cargo build --locked --release --manifest-path session-journal/Cargo.toml
      install -m 755 "${CARGO_TARGET_DIR:-session-journal/target}/release/burble-session-journal" priv/burble-session-journal
    fi
    mix deps.get --check-locked
    exec mix compile
    ;;
  resume)
    : "${BURBLE_GAME_JOURNAL_DIR:?resume requires the existing private journal directory}"
    export BURBLE_GAME_RECOVER=1
    shift
    exec mix burble.private_game "$@"
    ;;
  serve)
    unset BURBLE_GAME_RECOVER
    shift
    exec mix burble.private_game "$@"
    ;;
  *) echo 'Use prepare, serve, or resume INVITE_DIRECTORY SESSION AUDIENCE ROLE=CERT ...' >&2; exit 2 ;;
esac
