# SPDX-License-Identifier: MPL-2.0
#
# BurbleWeb.API.RoleController — admins appoint and remove moderators.

defmodule BurbleWeb.API.RoleController do
  use Phoenix.Controller, formats: [:json]

  alias Burble.Auth.Roles

  plug(BurbleWeb.Plugs.ActorRole)

  @doc ~S(`PUT /api/v1/users/:id/role` with `{"role": "moderator"}` or `{"role": "member"}`.)
  def update(conn, %{"id" => user_id, "role" => role}) when role in ["moderator", "member"] do
    role = String.to_existing_atom(role)

    case Roles.set_role(conn.assigns.user_id, user_id, role, conn.assigns.actor_perms) do
      :ok -> json(conn, %{status: "ok", user_id: user_id, role: role})
      {:error, :insufficient_permissions} -> error(conn, 403, "insufficient_permissions")
      {:error, :user_not_found} -> error(conn, 404, "user_not_found")
      {:error, :is_admin} -> error(conn, 409, "user_is_admin")
      {:error, :unavailable} -> error(conn, 503, "roles_unavailable")
    end
  end

  def update(conn, _params), do: error(conn, 400, "role must be moderator or member")

  defp error(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})
end
