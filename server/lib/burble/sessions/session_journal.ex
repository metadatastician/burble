# SPDX-License-Identifier: MPL-2.0
defmodule Burble.Sessions.SessionJournal do
  @moduledoc """
  Single-session journal for the private 0.8 profile. A backend atomically
  commits a record, sender deduplication index, recipient inboxes and header.
  A restart takes a fresh admission epoch and requires the same certified roster.
  Game ticks and application snapshots are opaque to the journal.
  """
  use GenServer
  alias Burble.Sessions.RedbJournal

  @protocol "0.8"
  @limits %{
    max_payload_bytes: 32_768,
    max_pending: 1024,
    max_records: 262_144,
    max_session_bytes: 64 * 1024 * 1024
  }
  def protocol, do: @protocol
  def limits, do: @limits

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def activate(session, game, roster, epoch, recover),
    do: call({:activate, session, game, roster, epoch, recover})

  def request(lease, operation), do: call({:request, lease, operation})

  @doc """
  Read-only management probe (#333). Reports only whether a journal is
  configured/active and whether writability and header replay were
  measured; no session, roster or record content is exposed. Unmeasured
  dimensions are `"unknown"`, never inferred healthy.
  """
  def management_status do
    if Process.whereis(__MODULE__) == nil do
      {:error, :not_configured}
    else
      {:ok, call(:management_status)}
    end
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  defp call(request) do
    GenServer.call(__MODULE__, request, 10_000)
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  @impl true
  def init(opts) do
    backend = Keyword.get(opts, :backend, RedbJournal)
    storage = backend.open!(Keyword.fetch!(opts, :directory))
    {:ok, %{backend: backend, storage: storage, header: nil}}
  end

  @impl true
  def handle_call({:activate, session, game, roster, epoch, recover}, _, %{header: nil} = state) do
    prior = get(state, "header")

    case {prior, recover} do
      {nil, false} ->
        seats =
          Map.new(roster, fn {role, _} ->
            {role, %{"sent" => 0, "inbox" => 0, "delivered" => 0, "command_seq" => nil}}
          end)

        header = %{
          "protocol" => @protocol,
          "session" => session,
          "game" => game,
          "roster" => roster,
          "revision" => 1,
          "epoch" => epoch,
          "tail" => 0,
          "bytes" => 0,
          "seats" => seats
        }

        activate_header(state, header)

      {%{"protocol" => @protocol, "session" => ^session, "game" => ^game, "roster" => ^roster} = h,
       true} ->
        activate_header(state, %{h | "revision" => h["revision"] + 1, "epoch" => epoch})

      {nil, true} ->
        {:reply, {:error, :no_journal_to_resume}, state}

      {_, false} ->
        {:reply, {:error, :journal_already_exists}, state}

      _ ->
        {:reply, {:error, :journal_roster_or_session_mismatch}, state}
    end
  end

  def handle_call(:management_status, _, %{header: nil} = state) do
    {:reply, %{configured: true, active: false, writable: "unknown", replay: "unknown"}, state}
  end

  def handle_call(:management_status, _, %{header: header} = state) do
    # Re-committing the unchanged header measures writability without
    # creating a record; reading it (and the tail row) back measures
    # header replay. Any backend failure is reported, not hidden.
    writable =
      try do
        :ok = state.backend.commit!(state.storage, %{"header" => header})
        true
      rescue
        _ -> false
      catch
        _, _ -> false
      end

    replay =
      try do
        stored = get(state, "header")

        cond do
          stored["protocol"] != @protocol -> false
          stored["tail"] != header["tail"] -> false
          header["tail"] > 0 and get(state, "row/#{header["tail"]}") == nil -> false
          true -> true
        end
      rescue
        _ -> false
      catch
        _, _ -> false
      end

    {:reply, %{configured: true, active: true, writable: writable, replay: replay}, state}
  end

  def handle_call({:activate, _, _, _, _, _}, _, state),
    do: {:reply, {:error, :already_active}, state}

  def handle_call(
        {:request, %{session_id: id, epoch: epoch, role: role, subject: subject}, op},
        _,
        %{header: %{"session" => id, "epoch" => epoch} = h} = state
      ) do
    if h["roster"][role] == subject and is_binary(subject) do
      {reply, next} = operate(op, role, h, state)
      {:reply, reply, next}
    else
      {:reply, {:error, :scope_mismatch}, state}
    end
  end

  def handle_call({:request, _, _}, _, state), do: {:reply, {:error, :stale_epoch}, state}

  # Unexpected exit of the exclusive database owner invalidates the authority.
  @impl true
  def handle_info({port, {:exit_status, _}}, %{storage: port} = state),
    do: {:stop, :journal_port_closed, state}

  @impl true
  def format_status(status),
    do:
      status
      |> Map.put(:state, :private_journal)
      |> Map.put(:message, :redacted)
      |> Map.put(:log, [])

  defp activate_header(state, header) do
    next = commit(state, header, %{})
    {:reply, {:ok, header["revision"]}, next}
  end

  defp get(state, key), do: state.backend.get!(state.storage, key)

  defp commit(state, header, values) do
    :ok = state.backend.commit!(state.storage, Map.put(values, "header", header))
    %{state | header: header}
  end

  defp operate(:position, role, h, state) do
    seat = h["seats"][role]

    result =
      Map.merge(seat, %{"capacity" => map_size(h["roster"]), "roster_revision" => h["revision"]})

    {{:ok, result}, state}
  end

  defp operate({:append, seq, bytes, command_seq}, role, h, state)
       when is_integer(seq) and seq > 0 and is_binary(bytes) and byte_size(bytes) > 0 and
              byte_size(bytes) <= @limits.max_payload_bytes do
    seat = h["seats"][role]
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    cond do
      seq <= seat["sent"] ->
        offset = get(state, "sent/#{role}/#{seq}")
        row = get(state, "row/#{offset}")

        if row["sha256"] == hash,
          do: {{:ok, receipt(h, row, true)}, state},
          else: {{:error, :idempotency_conflict}, state}

      seq != seat["sent"] + 1 ->
        {{:error, :sequence_gap}, state}

      command_seq != nil and
          (not is_integer(command_seq) or command_seq < 0 or command_seq > 9_007_199_254_740_991 or
             (is_integer(seat["command_seq"]) and command_seq <= seat["command_seq"])) ->
        {{:error, :invalid_command_sequence}, state}

      h["tail"] >= @limits.max_records or
          h["bytes"] + byte_size(bytes) > @limits.max_session_bytes ->
        {{:error, :session_full}, state}

      Enum.any?(h["seats"], fn {peer, s} ->
        peer != role and s["inbox"] - s["delivered"] >= @limits.max_pending
      end) ->
        {{:error, :backpressure}, state}

      true ->
        offset = h["tail"] + 1

        row = %{
          "offset" => offset,
          "writer" => role,
          "writer_seq" => seq,
          "committed_epoch" => h["epoch"],
          "sha256" => hash,
          "body" => Base.encode64(bytes)
        }

        records = %{"row/#{offset}" => row, "sent/#{role}/#{seq}" => offset}

        {seats, records} =
          Enum.reduce(h["seats"], {h["seats"], records}, fn
            {^role, s}, {seats, acc} ->
              {Map.put(seats, role, %{
                 s
                 | "sent" => seq,
                   "command_seq" => command_seq || s["command_seq"]
               }), acc}

            {peer, s}, {seats, acc} ->
              index = s["inbox"] + 1

              {Map.put(seats, peer, %{s | "inbox" => index}),
               Map.put(acc, "in/#{peer}/#{index}", offset)}
          end)

        h = %{h | "seats" => seats, "tail" => offset, "bytes" => h["bytes"] + byte_size(bytes)}
        {{:ok, receipt(h, row, false)}, commit(state, h, records)}
    end
  end

  defp operate({:read, cursor}, role, h, state) when is_integer(cursor) and cursor >= 0 do
    inbox = h["seats"][role]["inbox"]

    cond do
      cursor > inbox ->
        {{:error, :invalid_cursor}, state}

      cursor == inbox ->
        {{:ok, nil}, state}

      true ->
        offset = get(state, "in/#{role}/#{cursor + 1}")
        row = get(state, "row/#{offset}")
        {{:ok, Map.put(row, "cursor", cursor + 1)}, state}
    end
  end

  defp operate({:ack, stage, cursor, offset}, role, h, state)
       when stage in ["delivered", "applied"] and is_integer(cursor) and cursor > 0 and
              is_integer(offset) and offset > 0 do
    delivered = h["seats"][role]["delivered"]

    cond do
      cursor > h["seats"][role]["inbox"] or get(state, "in/#{role}/#{cursor}") != offset ->
        {{:error, :unknown_delivery}, state}

      cursor > delivered + 1 or (stage == "applied" and cursor > delivered) ->
        {{:error, :delivery_gap}, state}

      true ->
        key = "receipt/#{role}/#{offset}/#{stage}"

        {receipt, next} =
          case get(state, key) do
            nil ->
              receipt = %{
                "evidence" => stage,
                "issuer" => "participant",
                "participant_id" => h["roster"][role],
                "role" => role,
                "session_id" => h["session"],
                "attested_epoch" => h["epoch"],
                "cursor" => cursor,
                "offset" => offset
              }

              header =
                if stage == "delivered",
                  do: put_in(h, ["seats", role, "delivered"], max(cursor, delivered)),
                  else: h

              {receipt, commit(state, header, %{key => receipt})}

            receipt ->
              {receipt, state}
          end

        {{:ok, Map.put(receipt, "epoch", h["epoch"])}, next}
    end
  end

  defp operate({:status, offset, recipient}, role, h, state)
       when is_integer(offset) and offset > 0 and is_binary(recipient) do
    with true <- recipient != role and Map.has_key?(h["roster"], recipient),
         %{"writer" => ^role} <- get(state, "row/#{offset}") do
      key = "receipt/#{recipient}/#{offset}/"

      status = %{
        issuer: "session-journal",
        protocol: @protocol,
        session_id: h["session"],
        epoch: h["epoch"],
        writer: role,
        offset: offset,
        recipient: recipient,
        participant_id: h["roster"][recipient],
        delivered: get(state, key <> "delivered"),
        applied: get(state, key <> "applied")
      }

      {{:ok, status}, state}
    else
      _ -> {{:error, :unknown_delivery}, state}
    end
  end

  defp operate(_, _, _, state), do: {{:error, :invalid_journal_request}, state}

  defp receipt(h, row, duplicate) do
    Map.take(row, ["offset", "writer", "writer_seq", "committed_epoch", "sha256"])
    |> Map.merge(%{
      "protocol" => @protocol,
      "evidence" => "durable",
      "issuer" => "session-journal",
      "session_id" => h["session"],
      "epoch" => h["epoch"],
      "duplicate" => duplicate
    })
  end
end
