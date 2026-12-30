# SPDX-License-Identifier: MPL-2.0

import Config

config :burble, :game_session_mode, :local_legacy

# VeriSimDB for tests — use a separate port or test instance if available.
config :burble, Burble.Store,
  url: "http://localhost:8081",
  auth: :none,
  timeout: 10_000,
  # CI/test: VeriSimDB is not running. Start the Store in degraded offline
  # mode rather than refusing to boot — refusing collapses the whole
  # supervision tree and fails every app-dependent test (root cause of the
  # dead Elixir gate, burble#39). Production leaves offline_ok unset (false)
  # so a missing DB stays fail-fast.
  offline_ok: true

# Bans in memory only: every call to the absent database costs seconds. The
# saving is tested with a stand-in store.
config :burble, Burble.Moderation.Bans, store: nil

config :burble, BurbleWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "test_only_secret_key_base_for_testing_purposes_only_do_not_use_in_production",
  server: false

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
config :bcrypt_elixir, :log_rounds, 1

# Groove: stretch the periodic :check_heartbeats sweep so lease tests can
# send the sweep message directly and observe deterministic transitions
# (production default is 5s — see Burble.Groove).
config :burble, :groove_sweep_interval_ms, 3_600_000

# Swoosh: disable real email in test
config :swoosh, :api_client, false
config :burble, Burble.Mailer, adapter: Swoosh.Adapters.Test
