# SPDX-License-Identifier: MPL-2.0
#
# Burble.Auth.Roles — who is an admin or a moderator.

defmodule Burble.Auth.Roles do
  @moduledoc """
  Stored roles for registered accounts.

  An account is an `:admin`, a `:moderator` or, by default, a `:member`. The
  role is kept with the account in `Burble.Store` and read again for every
  request that needs it, never put in a token, so taking one away works at once.

  Admins appoint moderators through the API. Nobody can become an admin that
  way: an operator does it on the machine Burble runs on.

      bin/burble rpc 'Burble.Auth.Roles.make_admin("<user id>")'
      bin/burble rpc 'Burble.Auth.Roles.remove_admin("<user id>")'

  The user id is in the reply to registering or signing in. It is asked for
  instead of the email because sign-up does not verify addresses, so an email
  does not prove whose account it is.

  Roles apply to the whole installation, which today is one server.
  """

  require Logger

  alias Burble.{Audit, Permissions, Store}

  @type role :: :admin | :moderator | :member

  @doc """
  The user's role now.

  A guest, or an id with no account, is a `:member`. `{:error, :unavailable}`
  means the store could not say; callers must refuse, not guess.
  """
  @spec role(String.t()) :: {:ok, role()} | {:error, :unavailable}
  def role("guest_" <> _), do: {:ok, :member}

  def role(user_id) when is_binary(user_id) do
    case store(fn -> Store.get_user(user_id) end) do
      {:ok, %{is_admin: true}} -> {:ok, :admin}
      {:ok, %{role: "moderator"}} -> {:ok, :moderator}
      {:ok, _} -> {:ok, :member}
      {:error, :not_found} -> {:ok, :member}
      {:error, _} -> {:error, :unavailable}
    end
  end

  @doc """
  Make a user a moderator, or a member again. The actor needs `:manage_roles`.

  An admin's role cannot be changed here.
  """
  @spec set_role(String.t(), String.t(), :moderator | :member, MapSet.t()) ::
          :ok | {:error, :insufficient_permissions | :user_not_found | :is_admin | :unavailable}
  def set_role(actor_id, user_id, role, actor_perms) when role in [:moderator, :member] do
    if Permissions.has_permission?(actor_perms, :manage_roles) do
      case store(fn -> Store.get_user(user_id) end) do
        {:ok, %{is_admin: true}} -> {:error, :is_admin}
        {:ok, _} -> save(actor_id, user_id, %{role: Atom.to_string(role)})
        {:error, :not_found} -> {:error, :user_not_found}
        {:error, _} -> {:error, :unavailable}
      end
    else
      {:error, :insufficient_permissions}
    end
  end

  @doc "Make an account an admin. For the operator's console: it checks no permission."
  @spec make_admin(String.t()) :: :ok | {:error, term()}
  def make_admin(user_id), do: set_admin(user_id, true)

  @doc "Make an admin a member again. For the operator's console."
  @spec remove_admin(String.t()) :: :ok | {:error, term()}
  def remove_admin(user_id), do: set_admin(user_id, false)

  defp set_admin(user_id, admin?) do
    case store(fn -> Store.get_user(user_id) end) do
      {:ok, _} -> save("operator", user_id, %{is_admin: admin?, role: "member"})
      {:error, :not_found} -> {:error, :user_not_found}
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp save(actor_id, user_id, change) do
    case store(fn -> Store.update_user(user_id, change) end) do
      {:ok, _} ->
        Audit.log(:role_change, actor_id, Map.put(change, :target_id, user_id))
        :ok

      {:error, reason} ->
        Logger.error("[Roles] Role of #{user_id} not saved: #{inspect(reason)}")
        {:error, :unavailable}
    end
  end

  # The store is another process and may be down, or busy past the call timeout.
  defp store(fun) do
    fun.()
  catch
    :exit, reason -> {:error, {:store_unavailable, reason}}
  end
end
