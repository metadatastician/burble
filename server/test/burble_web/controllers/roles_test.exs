# SPDX-License-Identifier: MPL-2.0
#
# Tests for stored roles, through the HTTP routes and with real tokens: who may
# moderate, who may appoint, and what happens when the store cannot say.

defmodule BurbleWeb.API.RolesTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  require Phoenix.ChannelTest
  import Plug.Conn, only: [put_req_header: 3]
  import Burble.TestHelpers, only: [generate_room_id: 0]

  alias Burble.Auth.{Guardian, Roles}
  alias Burble.FakeVeriSimDB
  alias Burble.Moderation.Bans
  alias Burble.Rooms.{Room, RoomManager}
  alias Burble.Store

  @endpoint BurbleWeb.Endpoint

  setup do
    FakeVeriSimDB.use_for_test()
    room = generate_room_id()
    [admin, moderator, member, target] = for n <- 1..4, do: account(n)
    :ok = Roles.make_admin(admin)
    :ok = Roles.set_role(admin, moderator, :moderator, Burble.Permissions.role_template(:admin))
    {:ok, _} = RoomManager.join(room, target, %{display_name: "T"})
    %{room: room, admin: admin, moderator: moderator, member: member, target: target}
  end

  defp account(n) do
    {:ok, user} =
      Store.create_user(%{email: "u#{n}@example.test", display_name: "U#{n}", password_hash: "x"})

    user.id
  end

  defp as(user_id) do
    {:ok, token, _} = Guardian.create_access_token(%{id: user_id, display_name: "U"})
    build_conn() |> put_req_header("authorization", "Bearer " <> token)
  end

  defp kick(actor, room, target),
    do: post(as(actor), "/api/v1/rooms/#{room}/kick", %{user_id: target})

  defp appoint(actor, user, role),
    do: put(as(actor), "/api/v1/users/#{user}/role", %{role: role})

  defp ban(actor, target),
    do: post(as(actor), "/api/v1/servers/default/ban", %{user_id: target})

  defp unban(actor, target),
    do: delete(as(actor), "/api/v1/servers/default/bans/#{target}")

  defp present?(room, user) do
    {:ok, state} = Room.get_state(room)
    Map.has_key?(state.participants, user)
  end

  test "a moderator can kick and a member cannot", ctx do
    assert %{"error" => "insufficient_permissions"} =
             json_response(kick(ctx.member, ctx.room, ctx.target), 403)

    assert present?(ctx.room, ctx.target)
    assert json_response(kick(ctx.moderator, ctx.room, ctx.target), 200)
    refute present?(ctx.room, ctx.target)
  end

  test "an admin can ban and lift it; a moderator can do neither", ctx do
    on_exit(fn -> :ets.delete(Bans, {"default", ctx.target}) end)
    assert json_response(ban(ctx.moderator, ctx.target), 403)
    assert %{"status" => "ok"} = json_response(ban(ctx.admin, ctx.target), 200)
    assert Bans.banned?("default", ctx.target)
    assert json_response(unban(ctx.moderator, ctx.target), 403)
    assert Bans.banned?("default", ctx.target)
    assert json_response(unban(ctx.admin, ctx.target), 200)
    refute Bans.banned?("default", ctx.target)
  end

  test "only an admin appoints, and it works from the next request, both ways", ctx do
    assert json_response(appoint(ctx.moderator, ctx.member, "moderator"), 403)
    assert json_response(appoint(ctx.member, ctx.member, "moderator"), 403)

    assert json_response(appoint(ctx.admin, ctx.member, "moderator"), 200)
    assert json_response(kick(ctx.member, ctx.room, ctx.target), 200)

    {:ok, _} = RoomManager.join(ctx.room, ctx.target, %{display_name: "T"})
    assert json_response(appoint(ctx.admin, ctx.member, "member"), 200)
    assert json_response(kick(ctx.member, ctx.room, ctx.target), 403)
    assert present?(ctx.room, ctx.target)
  end

  test "nobody is made an admin through the API", ctx do
    assert json_response(appoint(ctx.admin, ctx.member, "admin"), 400)
    assert {:ok, :member} = Roles.role(ctx.member)
  end

  test "a moderator cannot act on an admin, and an admin's role is not changed here", ctx do
    {:ok, _} = RoomManager.join(ctx.room, ctx.admin, %{display_name: "A"})

    assert %{"error" => "user_is_admin"} =
             json_response(kick(ctx.moderator, ctx.room, ctx.admin), 403)

    assert present?(ctx.room, ctx.admin)
    assert json_response(appoint(ctx.admin, ctx.admin, "member"), 409)
    assert {:ok, :admin} = Roles.role(ctx.admin)
  end

  test "a moderator can kick a guest, who has no account", ctx do
    {:ok, _} = RoomManager.join(ctx.room, "guest_0011223344556677", %{display_name: "G"})
    assert json_response(kick(ctx.moderator, ctx.room, "guest_0011223344556677"), 200)
  end

  test "an account that does not exist cannot be appointed", ctx do
    assert json_response(appoint(ctx.admin, "nobody", "moderator"), 404)
    assert {:error, :user_not_found} = Roles.make_admin("nobody")
  end

  test "an admin who is removed is a member at once", ctx do
    :ok = Roles.remove_admin(ctx.admin)
    assert json_response(kick(ctx.admin, ctx.room, ctx.target), 403)
  end

  test "when the store cannot say, everybody is refused", ctx do
    FakeVeriSimDB.break(true)

    for actor <- [ctx.admin, ctx.moderator, ctx.member] do
      assert %{"error" => "roles_unavailable"} =
               json_response(kick(actor, ctx.room, ctx.target), 503)
    end

    assert json_response(appoint(ctx.admin, ctx.member, "moderator"), 503)
    FakeVeriSimDB.break(false)
    assert present?(ctx.room, ctx.target)
    assert {:ok, :member} = Roles.role(ctx.member)
  end

  test "signing in to the socket is refused, not crashed, when the store fails", ctx do
    {:ok, token, claims} = Guardian.create_access_token(%{id: ctx.member, display_name: "U"})
    FakeVeriSimDB.break(true)
    assert {:error, _} = Guardian.resource_from_claims(claims)
    assert :error = Phoenix.ChannelTest.connect(BurbleWeb.UserSocket, %{"token" => token})
  end

  test "changing the role leaves the rest of the account as it was", ctx do
    {:ok, before} = Store.get_user(ctx.member)
    assert json_response(appoint(ctx.admin, ctx.member, "moderator"), 200)
    {:ok, later} = Store.get_user(ctx.member)
    assert later == %{before | role: "moderator"}
  end

  test "signing up cannot set a role" do
    {:ok, attrs} =
      Burble.Auth.User.validate_registration(%{
        "email" => "x@example.test",
        "display_name" => "X",
        "password" => "correct-Horse-7-battery",
        "is_admin" => true,
        "role" => "moderator"
      })

    assert attrs.is_admin == false
    refute Map.has_key?(attrs, :role)
  end
end
