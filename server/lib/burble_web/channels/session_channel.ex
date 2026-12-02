# SPDX-License-Identifier: MPL-2.0
defmodule BurbleWeb.SessionChannel do
  @moduledoc "Private mTLS 0.8 channel. Control replies use Phoenix JSON; data uses MessagePack binary frames."
  use Phoenix.Channel
  alias Burble.Games
  alias Burble.Sessions.{Admission, SessionJournal}

  @format "msgpack-v1"
  @tier "private-journal-v1"

  @impl true
  def join("session:" <> session, params, socket) do
    with :journal <- Application.get_env(:burble, :game_session_mode),
         %{
           "protocol" => "0.8",
           "binary_format" => @format,
           "tier" => @tier,
           "game" => game,
           "role" => role,
           "epoch" => epoch
         } <- params,
         {:ok, credential} <- Admission.join_credential(params),
         {:ok, lease, receipt} <-
           Admission.claim(
             socket.assigns.session_identity,
             session,
             game,
             role,
             epoch,
             credential
           ),
         {:ok, position} <- current(lease, :position) do
      reply =
        receipt
        |> Map.merge(%{
          protocol: "0.8",
          game: game,
          binary_format: @format,
          tier: @tier,
          limits: SessionJournal.limits(),
          roster_revision: position["roster_revision"],
          capacity: position["capacity"],
          writer_seq: position["sent"],
          delivered_cursor: position["delivered"],
          last_seq: position["command_seq"]
        })

      {:ok, reply, socket |> assign(:lease, lease) |> assign(:profile, Games.fetch(game))}
    else
      {:error, reason} -> {:error, %{reason: reason}}
      _ -> {:error, %{reason: "unsupported_session_profile"}}
    end
  end

  @impl true
  def handle_in("append", {:binary, bytes}, socket) when byte_size(bytes) <= 32_768 do
    with {:ok, %{"writer_seq" => seq, "event" => event, "payload" => payload}} <-
           Msgpax.unpack(bytes),
         {:ok, cmd_seq} <- permission(event, payload, socket),
         {:ok, receipt} <- current(socket.assigns.lease, {:append, seq, bytes, cmd_seq}) do
      {:reply, {:ok, receipt}, socket}
    else
      {:error, reason} when is_atom(reason) -> {:reply, {:error, %{reason: reason}}, socket}
      _ -> {:reply, {:error, %{reason: "invalid_binary_record"}}, socket}
    end
  end

  def handle_in("next", %{"after" => cursor}, socket) do
    case current(socket.assigns.lease, {:read, cursor}) do
      {:ok, nil} ->
        {:reply, {:ok, %{empty: true}}, socket}

      {:ok, row} ->
        row =
          Map.update!(row, "body", fn encoded ->
            encoded |> Base.decode64!() |> Msgpax.Bin.new()
          end)

        {:reply, {:ok, {:binary, Msgpax.pack!(row, iodata: false)}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("receipt", %{"evidence" => stage, "cursor" => cursor, "offset" => offset}, socket) do
    case current(socket.assigns.lease, {:ack, stage, cursor, offset}) do
      {:ok, receipt} -> {:reply, {:ok, receipt}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in("receipt_status", %{"recipient" => recipient, "offset" => offset}, socket) do
    case current(socket.assigns.lease, {:status, offset, recipient}) do
      {:ok, receipt} -> {:reply, {:ok, receipt}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  def handle_in(_, _, socket), do: {:reply, {:error, %{reason: "unsupported_message"}}, socket}

  @impl true
  def handle_info(:session_fenced, socket), do: {:stop, {:shutdown, :session_fenced}, socket}

  @impl true
  def terminate(_, %{assigns: %{lease: lease}}), do: Admission.leave(lease)
  def terminate(_, _), do: :ok

  defp current(lease, op),
    do: Admission.with_current_result(lease, fn -> SessionJournal.request(lease, op) end)

  # Admission owns the certified roster. An unregistered application can only
  # publish its own typed data messages. Registered game profiles own their command table.
  defp permission("message", %{"type" => type}, %{assigns: %{profile: :error}})
       when is_binary(type) and byte_size(type) in 1..128, do: {:ok, nil}

  defp permission("command", %{"cmd" => tag, "seq" => seq}, %{
         assigns: %{profile: {:ok, profile}, lease: lease}
       })
       when is_binary(tag) and is_integer(seq) do
    if Games.sender_for(profile, tag) in [:either, lease.role],
      do: {:ok, seq},
      else: {:error, :command_denied}
  end

  defp permission("event", %{"event" => tag}, %{assigns: %{profile: {:ok, _}}})
       when is_binary(tag), do: {:ok, nil}

  defp permission(_, _, _), do: {:error, :invalid_payload}
end

defmodule BurbleWeb.SessionSocket do
  @moduledoc false
  use Phoenix.Socket
  channel("session:*", BurbleWeb.SessionChannel)
  @impl true
  defdelegate connect(params, socket, info), to: BurbleWeb.PrivateGameSocket
  @impl true
  def id(_), do: nil
end
