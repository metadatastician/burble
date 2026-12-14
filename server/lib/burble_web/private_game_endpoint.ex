# SPDX-License-Identifier: MPL-2.0
defmodule BurbleWeb.PrivateGameSocket do
  @moduledoc "Game-only socket for the mutual TLS listener. The transport supplies the principal."
  use Phoenix.Socket
  require Record

  Record.defrecordp(
    :otp_cert,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :otp_tbs,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :validity,
    :Validity,
    Record.extract(:Validity, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  channel("game:*", BurbleWeb.GameChannel)
  channel("paired:*", BurbleWeb.PrivateGamePickupChannel)

  @impl true
  def connect(_params, socket, %{uri: uri, peer_data: %{ssl_cert: der}}) when is_binary(der) do
    expected = BurbleWeb.PrivateGameEndpoint.struct_url()

    with true <-
           uri.scheme == "https" and uri.host == expected.host and uri.port == expected.port,
         {:ok, expiry} <- expires_at(der),
         true <- expiry > System.system_time(:second) do
      subject = :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)
      {:ok, assign(socket, :session_identity, %{subject: subject, expires_at: expiry})}
    else
      _ -> :error
    end
  end

  def connect(_, _, _), do: :error

  @impl true
  def id(_socket), do: nil

  # TLS validates the chain at connection time. Admission also checks this
  # leaf expiry during every protected effect on a long-lived connection.
  defp expires_at(der) do
    cert = :public_key.pkix_decode_cert(der, :otp)
    tbs = otp_cert(cert, :tbsCertificate)
    validity = otp_tbs(tbs, :validity)

    case validity(validity, :notAfter) do
      {:utcTime, value} ->
        <<year::binary-size(2), rest::binary>> = to_string(value)
        iso_time(if(year < "50", do: "20", else: "19") <> year <> rest)

      {:generalTime, value} ->
        iso_time(to_string(value))
    end
  end

  defp iso_time(
         <<year::binary-size(4), month::binary-size(2), day::binary-size(2), hour::binary-size(2),
           minute::binary-size(2), second::binary-size(2), "Z">>
       ) do
    with {:ok, dt, 0} <-
           DateTime.from_iso8601("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}Z") do
      {:ok, DateTime.to_unix(dt)}
    end
  end

  defp iso_time(_), do: :error
end

defmodule BurbleWeb.PrivateGamePickupChannel do
  @moduledoc "Certificate-bound current assignment lookup on the private TLS endpoint."
  use Phoenix.Channel

  @impl true
  def join(
        "paired:" <> audience,
        %{"role" => role} = params,
        %{assigns: %{session_identity: identity}} = socket
      ) do
    case Burble.Sessions.Admission.pickup(identity, audience, role, Map.get(params, "session")) do
      {:ok, assignment} -> {:ok, assignment, socket}
      {:error, :choose_session} -> {:error, %{reason: "choose_session"}}
      _ -> {:error, %{reason: "no_current_assignment"}}
    end
  end

  def join(_, _, _), do: {:error, %{reason: "no_current_assignment"}}
end

defmodule BurbleWeb.PrivateGameEndpoint do
  @moduledoc "Dedicated TLS endpoint for private game channels."
  use Phoenix.Endpoint, otp_app: :burble

  socket("/voice", BurbleWeb.PrivateGameSocket,
    websocket: [max_frame_size: 16_384, connect_info: [:peer_data, :uri]],
    longpoll: false
  )

  socket("/session", BurbleWeb.SessionSocket,
    websocket: [max_frame_size: 65_536, connect_info: [:peer_data, :uri]],
    longpoll: false
  )

  # Read-only management contract (#333): mTLS + fingerprint allowlist,
  # fail-closed. All other HTTP paths still 404.
  plug(BurbleWeb.Plugs.ManagementStatus)
  plug(:missing)
  defp missing(conn, _opts), do: Plug.Conn.send_resp(conn, 404, "")
end
