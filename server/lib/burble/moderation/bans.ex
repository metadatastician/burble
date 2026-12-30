# SPDX-License-Identifier: MPL-2.0
#
# Burble.Moderation.Bans — who is banned from which server.

defmodule Burble.Moderation.Bans do
  @moduledoc """
  The ban list: checked from memory, saved through `Burble.Store`.

  Every room asks `banned?/2` before it lets a user in, so the answer comes
  from an ETS table and never waits on the database. A new ban goes into the
  table first and then to the store, so it holds at once even when the store
  is down; `add/1` says which of the two happened.

  At start the saved bans are read back. Until that has worked, a user banned
  before the restart is not yet known here. It is retried, and logged each
  time it fails.

  ## Configuration

      config :burble, Burble.Moderation.Bans,
        store: Burble.Store,       # nil keeps bans in memory only
        load_retry_ms: 30_000
  """

  use GenServer

  require Logger

  @table __MODULE__

  @type ban :: Burble.Moderation.ban_record()

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Is this user banned from this server now? An expired ban does not count."
  @spec banned?(String.t(), String.t()) :: boolean()
  def banned?(server_id, user_id) do
    case :ets.lookup(@table, {server_id, user_id}) do
      [{_key, ban}] -> in_force?(ban)
      [] -> false
    end
  end

  @doc """
  Record a ban. It is in force when this returns.

  `:saved` means it will also survive a restart; `:not_saved` that the store
  did not confirm it.
  """
  @spec add(ban()) :: :saved | :not_saved
  def add(ban) do
    # In force before anything slow happens.
    insert(ban)

    result =
      one_at_a_time(ban.server_id, ban.user_id, fn ->
        # Again: an older ban may have been lifted while this one waited.
        insert(ban)
        with_store(& &1.save_ban(ban))
      end)

    case result do
      :ok ->
        :saved

      {:error, reason} ->
        Logger.error(
          "[Bans] Ban of #{ban.user_id} from #{ban.server_id} holds until restart " <>
            "but was not saved: #{inspect(reason)}"
        )

        :not_saved
    end
  end

  @doc """
  Lift a ban.

  The saved ban is removed first. If that fails the ban stays, since it would
  otherwise come back at the next restart.
  """
  @spec remove(String.t(), String.t()) :: :ok | {:error, term()}
  def remove(server_id, user_id) do
    one_at_a_time(server_id, user_id, fn ->
      result =
        if store(), do: with_store(& &1.delete_ban(server_id, user_id)), else: :ok

      # Marked, not deleted: a load under way may have read the ban already, and
      # it only adds users who have no entry.
      if result == :ok, do: :ets.insert(@table, {{server_id, user_id}, :lifted})
      result
    end)
  end

  # ── Server Callbacks ──

  @impl true
  def init(_opts) do
    # Public: callers write their own bans, so a slow store holds up only the
    # moderator who is waiting for it.
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state), do: load(state)

  @impl true
  def handle_info(:load, state), do: load(state)
  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private ──

  defp load(state) do
    case store() && with_store(& &1.list_bans()) do
      nil ->
        :ok

      {:ok, bans} ->
        # Only the newest ban of a user counts, even if it has run out and an
        # older one has not. And never write over a ban made since the start.
        bans
        |> Enum.sort_by(& &1.banned_at, {:desc, DateTime})
        |> Enum.uniq_by(&{&1.server_id, &1.user_id})
        |> Enum.filter(&in_force?/1)
        |> Enum.each(&:ets.insert_new(@table, {{&1.server_id, &1.user_id}, &1}))

        # Nothing is loaded after this, so the marks have done their work.
        :ets.match_delete(@table, {:_, :lifted})

        # Users may have come in before their ban was known.
        Burble.Moderation.enforce_bans()

      {:error, reason} ->
        Logger.warning(
          "[Bans] Saved bans not loaded, so they are not enforced yet: #{inspect(reason)}"
        )

        Process.send_after(self(), :load, config(:load_retry_ms, 30_000))
    end

    {:noreply, state}
  end

  defp insert(ban), do: :ets.insert(@table, {{ban.server_id, ban.user_id}, ban})

  # Making and lifting a ban each change the table and the store. For one user
  # they take turns, or the two could end up disagreeing.
  defp one_at_a_time(server_id, user_id, fun),
    do: :global.trans({{__MODULE__, server_id, user_id}, self()}, fun, [node()])

  defp in_force?(:lifted), do: false
  defp in_force?(%{expires_at: nil}), do: true

  defp in_force?(%{expires_at: expires_at}),
    do: DateTime.compare(DateTime.utc_now(), expires_at) == :lt

  # The store is another process and may be down, or busy past the call timeout.
  defp with_store(fun) do
    case store() do
      nil -> {:error, :no_store}
      store -> fun.(store)
    end
  catch
    :exit, reason -> {:error, {:store_unavailable, reason}}
  end

  defp store, do: config(:store, Burble.Store)

  defp config(key, default),
    do: :burble |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
