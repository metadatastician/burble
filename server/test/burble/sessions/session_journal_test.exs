# SPDX-License-Identifier: MPL-2.0
defmodule Burble.Sessions.SessionJournalTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Burble.Sessions.SessionJournal

  defmodule FaultBackend do
    @behaviour Burble.Sessions.JournalBackend
    def open!(fixture), do: fixture
    def get!(pid, key), do: Agent.get(pid, fn {values, _} -> Map.get(values, key) end)

    def commit!(pid, writes) do
      fault =
        Agent.get_and_update(pid, fn {values, fault} ->
          next = if fault == :before, do: values, else: Map.merge(values, writes)
          {fault, {next, :none}}
        end)

      if fault != :none, do: exit(:commit_outcome_unknown)
      :ok
    end
  end

  for fault <- [:before, :after] do
    @fault fault
    test "an uncertain commit #{@fault} durable storage issues no receipt and retries exactly once" do
      {:ok, store} = Agent.start_link(fn -> {%{}, :none} end)
      journal = {SessionJournal, directory: store, backend: FaultBackend}
      start_supervised!(journal, restart: :temporary)
      seats = %{"writer" => "a", "reader" => "b"}
      old = %{session_id: "s", epoch: "old", role: "writer", subject: "a"}
      assert {:ok, 1} = SessionJournal.activate("s", "review", seats, "old", false)
      Agent.update(store, fn {values, _} -> {values, @fault} end)
      append = {:append, 1, "same bytes", nil}

      capture_log(fn ->
        assert {:error, :journal_unavailable} = SessionJournal.request(old, append)
      end)

      start_supervised!(journal, restart: :temporary)
      assert {:ok, 2} = SessionJournal.activate("s", "review", seats, "new", true)
      assert {:error, :stale_epoch} = SessionJournal.request(old, append)
      writer = %{old | epoch: "new"}

      assert {:ok, %{"offset" => 1, "duplicate" => duplicate}} =
               SessionJournal.request(writer, append)

      assert duplicate == (@fault == :after)
      reader = %{writer | role: "reader", subject: "b"}
      assert {:ok, %{"offset" => 1}} = SessionJournal.request(reader, {:read, 0})
      assert {:ok, nil} = SessionJournal.request(reader, {:read, 1})
    end
  end
end
