# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
defmodule BurbleWeb.Plugs.ManagementStatus do
  @moduledoc """
  Serves `GET /management/v1/status` on the private mTLS endpoint only.

  Fail-closed authorisation: the peer certificate's SHA-256 fingerprint
  must be listed in `BURBLE_MANAGEMENT_CLIENT_SHA256` (comma-separated,
  lowercase hex). Unset allowlist, absent certificate, or an unlisted
  fingerprint all refuse with 403 and no status data. The fingerprint is
  a public identifier, not a secret; the mTLS handshake remains the
  authentication. Every other path passes through untouched.
  """

  import Plug.Conn

  @path "/management/v1/status"

  def init(opts), do: opts

  def call(%Plug.Conn{method: "GET", request_path: @path} = conn, _opts) do
    if authorized?(peer_fingerprint(conn), allowlist()) do
      conn = fetch_query_params(conn)

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(200, Jason.encode!(Burble.Management.Status.document(conn.query_params)))
      |> halt()
    else
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(403, Jason.encode!(%{"error" => "management_not_authorized"}))
      |> halt()
    end
  end

  def call(conn, _opts), do: conn

  @doc "An empty allowlist authorises nobody; comparison is exact."
  def authorized?(fingerprint, allowlist)
      when is_binary(fingerprint) and is_list(allowlist) do
    fingerprint in allowlist
  end

  def authorized?(_, _), do: false

  @doc "Parse the operator allowlist; malformed entries are dropped, never widened."
  def parse_allowlist(nil), do: []

  def parse_allowlist(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&Regex.match?(~r/\A[0-9a-f]{64}\z/, &1))
  end

  defp allowlist do
    Application.get_env(:burble, :management_client_sha256) ||
      parse_allowlist(System.get_env("BURBLE_MANAGEMENT_CLIENT_SHA256"))
  end

  defp peer_fingerprint(conn) do
    case get_peer_data(conn) do
      %{ssl_cert: der} when is_binary(der) ->
        :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end
end
