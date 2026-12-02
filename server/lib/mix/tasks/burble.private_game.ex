# SPDX-License-Identifier: MPL-2.0
defmodule Mix.Tasks.Burble.PrivateGame do
  @shortdoc "Start a TLS game host and issue certificate-bound seat invites"
  @moduledoc """
  mix burble.private_game INVITE_DIRECTORY SESSION AUDIENCE ROLE=CLIENT_CERT.pem ...

  The operator supplies each participant's public certificate. Private keys
  stay on the clients. The output directory must be new and its parent private.
  """
  use Mix.Task
  alias Burble.Sessions.{Admission, SessionJournal}

  @impl true
  def run([directory, session, audience | assignments]) do
    unless Mix.env() == :prod and System.get_env("BURBLE_PROFILE") == "private-game",
      do: Mix.raise("set MIX_ENV=prod and BURBLE_PROFILE=private-game")

    Mix.Task.run("app.start")
    journal? = Application.get_env(:burble, :game_session_mode) == :journal

    roster =
      Map.new(assignments, fn assignment ->
        [role, cert] = String.split(assignment, "=", parts: 2)
        [{:Certificate, der, :not_encrypted}] = cert |> File.read!() |> :public_key.pem_decode()
        {role, :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)}
      end)

    unless map_size(roster) == length(assignments), do: Mix.raise("duplicate seat assignment")

    case Burble.Games.fetch(audience) do
      {:ok, profile} ->
        unless Enum.sort(Map.keys(roster)) == Enum.sort(profile.roles()),
          do: Mix.raise("the roster must assign exactly one certificate to each game role")

      :error when journal? ->
        :ok

      :error ->
        Mix.raise("the text game host requires a registered game profile")
    end

    # Never reuse an existing directory or print a ticket. A failed provision
    # shuts the one-shot host down; a restart produces a fresh epoch.
    File.mkdir!(directory)
    File.chmod!(directory, 0o700)

    ttl =
      case Integer.parse(System.get_env("BURBLE_GAME_TTL_SECONDS", "1800")) do
        {seconds, ""} when seconds in 1..3600 -> seconds
        _ -> Mix.raise("BURBLE_GAME_TTL_SECONDS must be between 1 and 3600")
      end

    monitor = Process.monitor(Process.whereis(Admission))
    {:ok, provision} = Admission.create(session, audience, roster, ttl_seconds: ttl)

    {protocol, path, negotiated} =
      if journal? do
        recover = System.get_env("BURBLE_GAME_RECOVER") == "1"

        case SessionJournal.activate(session, audience, roster, provision.epoch, recover) do
          {:ok, revision} ->
            {"0.8", "/session/websocket",
             %{
               roster_revision: revision,
               capacity: map_size(roster),
               binary_format: "msgpack-v1",
               tier: "private-journal-v1"
             }}

          {:error, reason} ->
            Mix.raise("cannot activate the session journal: #{reason}")
        end
      else
        {"admission-v1", "/voice/websocket", %{}}
      end

    endpoint =
      String.replace_prefix(BurbleWeb.PrivateGameEndpoint.url(), "https://", "wss://") <> path

    for {role, grant} <- provision.grants do
      invite = %{
        protocol: protocol,
        endpoint: endpoint,
        session_id: session,
        game: audience,
        role: role,
        epoch: provision.epoch,
        expires_at: provision.expires_at,
        ticket: grant.ticket,
        participant_id: grant.participant_id
      }

      path = Path.join(directory, role <> ".json")
      File.write!(path, Jason.encode!(Map.merge(invite, negotiated)), [:exclusive])
      File.chmod!(path, 0o600)
    end

    # The file invitation remains available to existing callers. A paired client
    # retrieves only its own assignment over the already authenticated listener.
    settings =
      case System.get_env("BURBLE_GAME_SETTINGS_FILE") do
        nil ->
          %{}

        file ->
          with {:ok, %{size: n}} when n in 1..4096 <- File.stat(file),
               {:ok, bytes} <- File.read(file),
               {:ok, map} when is_map(map) <- Jason.decode(bytes) do
            map
          else
            _ -> Mix.raise("expected a public game settings object of at most 4096 bytes")
          end
      end

    :ok = Admission.enable_pickup(session, provision.epoch, Path.expand(directory), settings)
    expiry = DateTime.from_unix!(provision.expires_at)

    Mix.shell().info(
      "Seat invitations written. Session expires at #{DateTime.to_iso8601(expiry)}."
    )

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} ->
        Mix.raise("Admission authority stopped. Restart the host with a fresh invite directory.")
    after
      max(0, provision.expires_at - System.system_time(:second)) * 1000 ->
        Mix.shell().info("Private session expired. Restart the host for new invitations.")
    end
  end

  def run(_), do: Mix.raise("expected INVITE_DIRECTORY SESSION AUDIENCE ROLE=CERT ...")
end
