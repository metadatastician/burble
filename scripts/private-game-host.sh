#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Operator interface for the production private game host.
set -euo pipefail
cd "$(dirname "$0")/../server"
export MIX_ENV=prod BURBLE_PROFILE=private-game
case "${1:-}" in
  prepare)
    # crc may have cached an absolute include path from another build host.
    export ERTS_INCLUDE_DIR
    ERTS_INCLUDE_DIR=$(elixir -e 'IO.write(Path.join([to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}", "include"]))')
    [[ -r "$ERTS_INCLUDE_DIR/erl_nif.h" ]]
    mix deps.get --check-locked
    exec mix compile
    ;;
  serve)
    shift
    exec mix burble.private_game "$@"
    ;;
  *) echo 'Use prepare or serve INVITE_DIRECTORY SESSION AUDIENCE ROLE=CERT ...' >&2; exit 2 ;;
esac
