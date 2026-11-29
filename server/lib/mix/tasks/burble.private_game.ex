# SPDX-License-Identifier: MPL-2.0
defmodule Mix.Tasks.Burble.PrivateGame do
  @shortdoc "Start a TLS game host and issue certificate-bound seat invites"
  @moduledoc """
  mix burble.private_game INVITE_DIRECTORY SESSION AUDIENCE ROLE=CLIENT_CERT.pem ...

  The operator supplies each participant's public certificate. Private keys
  stay on the clients. The output directory must be new and its parent private.
  """
  use Mix.Task
  alias Burble.Sessions.Admission

  @impl true
  def run([directory, session, audience | assignments]) do
    unless Mix.env() == :prod and System.get_env("BURBLE_PROFILE") == "private-game",
      do: Mix.raise("set MIX_ENV=prod and BURBLE_PROFILE=private-game")

    Mix.Task.run("app.start")
    {:ok, profile} = Burble.Games.fetch(audience)

    roster =
      Map.new(assignments, fn assignment ->
        [role, cert] = String.split(assignment, "=", parts: 2)
        [{:Certificate, der, :not_encrypted}] = cert |> File.read!() |> :public_key.pem_decode()
        {role, :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)}
      end)

    unless map_size(roster) == length(assignments) and
             Enum.sort(Map.keys(roster)) == Enum.sort(profile.roles()),
           do: Mix.raise("the roster must assign exactly one certificate to each game role")

    # Never reuse an existing directory or print a ticket. A failed provision
    # shuts the one-shot host down; a restart produces a fresh epoch.
    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    {:ok, provision} = Admission.create(session, audience, roster)

    endpoint =
      String.replace_prefix(BurbleWeb.PrivateGameEndpoint.url(), "https://", "wss://") <>
        "/voice/websocket"

    for {role, grant} <- provision.grants do
      invite = %{
        protocol: provision.protocol,
        endpoint: endpoint,
        session_id: session,
        game: audience,
        role: role,
        epoch: provision.epoch,
        ticket: grant.ticket,
        participant_id: grant.participant_id
      }

      path = Path.join(directory, role <> ".json")
      File.write!(path, Jason.encode!(invite), [:exclusive])
      File.chmod!(path, 0o600)
    end

    Mix.shell().info("Seat invitations written. Waiting for authenticated clients.")
    Process.sleep(:infinity)
  end

  def run(_), do: Mix.raise("expected INVITE_DIRECTORY SESSION AUDIENCE ROLE=CERT ...")
end
