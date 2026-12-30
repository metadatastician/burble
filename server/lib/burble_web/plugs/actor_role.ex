# SPDX-License-Identifier: MPL-2.0
#
# BurbleWeb.Plugs.ActorRole — what the caller may do, from their stored role.

defmodule BurbleWeb.Plugs.ActorRole do
  @moduledoc """
  Looks up the caller's role and assigns `:actor_role` and `:actor_perms`.

  Runs after `Burble.Auth.GuardianPipeline`. Answers 503 if the role cannot be
  read, so that a store failure never decides what somebody may do.
  """

  import Plug.Conn

  alias Burble.Auth.Roles
  alias Burble.Permissions

  def init(opts), do: opts

  def call(%{assigns: %{is_guest: true}} = conn, _opts), do: assign_role(conn, :guest)

  def call(conn, _opts) do
    case Roles.role(conn.assigns.user_id) do
      {:ok, role} -> assign_role(conn, role)
      {:error, :unavailable} -> refuse(conn, 503, "roles_unavailable")
    end
  end

  @doc "Answer with a JSON error and stop."
  def refuse(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
    |> halt()
  end

  defp assign_role(conn, role) do
    conn
    |> assign(:actor_role, role)
    |> assign(:actor_perms, Permissions.role_template(role))
  end
end
