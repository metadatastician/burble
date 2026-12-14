# SPDX-License-Identifier: MPL-2.0
defmodule Burble.Management.StatusTest do
  use ExUnit.Case, async: false

  alias Burble.Management.Status
  alias Burble.Sessions.SessionJournal
  alias BurbleWeb.Plugs.ManagementStatus

  @journal_unknown %{configured: false, active: false, writable: "unknown", replay: "unknown"}

  test "undeclared version is unknown, never assumed compatible" do
    doc = Status.document(%{}, %{journal: @journal_unknown, admission_ready: "unknown"})
    assert doc["contract"] == "burble-management-v1"
    assert doc["version_compatible"] == "unknown"
    assert doc["admission_ready"] == "unknown"
    assert doc["durable_journal_writable"] == "unknown"
    assert doc["replay_ready"] == "unknown"
    assert doc["supported"]["protocol"] == "0.8"
  end

  test "exact-match declaration is compatible; any mismatch is not" do
    probes = %{journal: @journal_unknown, admission_ready: true}

    assert Status.document(
             %{"protocol" => "0.8", "binary_format" => "msgpack-v1", "tier" => "private-journal-v1"},
             probes
           )["version_compatible"] == true

    assert Status.document(%{"protocol" => "0.7"}, probes)["version_compatible"] == false
    # Partial declaration cannot prove full compatibility.
    assert Status.document(%{"protocol" => "0.8"}, probes)["version_compatible"] == "unknown"
  end

  test "document exposes no session or participant data" do
    doc = Status.document(%{}, %{journal: @journal_unknown, admission_ready: true})

    assert Map.keys(doc) |> Enum.sort() ==
             ~w(admission_ready contract durable_journal_writable journal_active
                journal_configured replay_ready supported transport_reachable
                version_compatible)
  end

  test "allowlist fails closed: empty, malformed and unlisted fingerprints refuse" do
    fp = String.duplicate("a", 64)
    refute ManagementStatus.authorized?(fp, [])
    refute ManagementStatus.authorized?(fp, ManagementStatus.parse_allowlist("not-a-fingerprint"))
    refute ManagementStatus.authorized?(nil, [fp])
    assert ManagementStatus.authorized?(fp, ManagementStatus.parse_allowlist(" #{fp} , junk"))
  end

  defmodule MemoryBackend do
    @behaviour Burble.Sessions.JournalBackend
    def open!(fixture), do: fixture
    def get!(pid, key), do: Agent.get(pid, &Map.get(&1, key))

    def commit!(pid, writes) do
      Agent.update(pid, &Map.merge(&1, writes))
      :ok
    end
  end

  test "journal probe measures writability and replay only once active" do
    {:ok, store} = Agent.start_link(fn -> %{} end)

    start_supervised!(
      {SessionJournal, directory: store, backend: MemoryBackend},
      restart: :temporary
    )

    assert {:ok, %{configured: true, active: false, writable: "unknown", replay: "unknown"}} =
             SessionJournal.management_status()

    seats = %{"writer" => "a", "reader" => "b"}
    assert {:ok, 1} = SessionJournal.activate("s", "review", seats, "epoch", false)

    assert {:ok, %{configured: true, active: true, writable: true, replay: true}} =
             SessionJournal.management_status()

    # The probe created no record.
    writer = %{session_id: "s", epoch: "epoch", role: "writer", subject: "a"}
    assert {:ok, %{"offset" => 1}} = SessionJournal.request(writer, {:append, 1, "x", nil})

    assert {:ok, %{writable: true, replay: true}} = SessionJournal.management_status()
  end
end
