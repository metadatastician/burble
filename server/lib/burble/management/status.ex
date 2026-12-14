# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
defmodule Burble.Management.Status do
  @moduledoc """
  Versioned, read-only management contract for deployment consumers (#333).

  This is the source of truth Game-Server-Admin #125 stage 4 probes. It
  reports five dimensions, each measured or explicitly `"unknown"`:

    * `transport_reachable` — measured by the request arriving on the
      private mTLS endpoint; never inferred from an HTTP 200 elsewhere.
    * `version_compatible` — exact-match against the consumer's declared
      `protocol` / `binary_format` / `tier`. Undeclared means `"unknown"`,
      a mismatch means `false`. Supported values are always reported.
    * `admission_ready` — the admission authority answered a readiness
      call. No session, roster or participant data is exposed.
    * `durable_journal_writable` — an active journal re-committed its own
      unchanged header. No journal, or no active session, is `"unknown"`.
    * `replay_ready` — the journal header (and tail row, if any) was read
      back from durable storage and matched. Otherwise `"unknown"`.

  There is deliberately no session summary, per-player data or history:
  scope, retention and audit for those are not agreed (see ADR-0020).
  """

  alias Burble.Sessions.{Admission, SessionJournal}

  @contract "burble-management-v1"
  @supported %{
    "protocol" => "0.8",
    "binary_format" => "msgpack-v1",
    "tier" => "private-journal-v1"
  }

  def contract, do: @contract
  def supported, do: @supported

  @doc """
  Build the status document. `declared` is the consumer's declared
  protocol/binary_format/tier (any subset, string keys). `probes` may
  inject measured values for tests; by default the live authorities are
  probed.
  """
  def document(declared \\ %{}, probes \\ %{}) do
    journal = Map.get_lazy(probes, :journal, &journal_probe/0)

    %{
      "contract" => @contract,
      "supported" => @supported,
      "transport_reachable" => Map.get(probes, :transport_reachable, true),
      "version_compatible" => version_compatible(declared),
      "admission_ready" => Map.get_lazy(probes, :admission_ready, &Admission.ready?/0),
      "durable_journal_writable" => journal.writable,
      "replay_ready" => journal.replay,
      "journal_configured" => journal.configured,
      "journal_active" => journal.active
    }
  end

  @doc "Exact-match compatibility; undeclared dimensions are unknown, never assumed."
  def version_compatible(declared) when is_map(declared) do
    declared = Map.take(declared, Map.keys(@supported))

    cond do
      map_size(declared) == 0 ->
        "unknown"

      Enum.any?(declared, fn {key, value} -> @supported[key] != value end) ->
        false

      map_size(declared) == map_size(@supported) ->
        true

      true ->
        "unknown"
    end
  end

  def version_compatible(_), do: "unknown"

  defp journal_probe do
    case SessionJournal.management_status() do
      {:ok, status} -> status
      {:error, :not_configured} -> %{configured: false, active: false, writable: "unknown", replay: "unknown"}
      _ -> %{configured: true, active: false, writable: "unknown", replay: "unknown"}
    end
  end
end
