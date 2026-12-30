# SPDX-License-Identifier: MPL-2.0
#
# Tests for Burble.Moderation against a running Room and Media.Engine.
#
# moderation_test.exs stops at the permission guard, so a moderator acting on
# somebody who really is in the room was never exercised.

defmodule Burble.ModerationRoomTest do
  use ExUnit.Case, async: false

  import Burble.TestHelpers, only: [generate_room_id: 0, generate_user_id: 0]

  alias Burble.Media.Engine
  alias Burble.Moderation
  alias Burble.Permissions
  alias Burble.Rooms.{Room, RoomManager}

  setup do
    room_id = generate_room_id()
    target = generate_user_id()
    {:ok, _} = RoomManager.join(room_id, target, %{display_name: "Target"})
    on_exit(fn -> Engine.destroy_room_session(room_id) end)
    %{room: room_id, target: target, admin: Permissions.role_template(:admin)}
  end

  defp with_media(%{room: room, target: target}) do
    {:ok, _} = Engine.create_room_session(room)
    {:ok, _} = Engine.add_peer(room, target)
    :ok
  end

  defp muted?(room, user),
    do: get_in(:sys.get_state(Engine), [:sessions, room, :peers, user, :muted])

  defp present?(room, user) do
    case Room.get_state(room) do
      {:ok, state} -> Map.has_key?(state.participants, user)
      {:error, _} -> false
    end
  end

  test "kick removes a user who is in the room", ctx do
    assert :ok = Moderation.kick("mod", ctx.target, ctx.room, "reason", ctx.admin)
    refute present?(ctx.room, ctx.target)
  end

  test "kick still refuses a user who is not in the room", ctx do
    assert {:error, :user_not_found} =
             Moderation.kick("mod", "somebody-else", ctx.room, "reason", ctx.admin)

    assert present?(ctx.room, ctx.target)
  end

  test "move takes the user from one room to the other", ctx do
    to = generate_room_id()
    assert :ok = Moderation.move("mod", ctx.target, ctx.room, to, ctx.admin)
    refute present?(ctx.room, ctx.target)
    assert present?(to, ctx.target)
  end

  test "mute sets the peer muted in the media engine", ctx do
    with_media(ctx)
    assert {:ok, %{user_id: _}} = Moderation.mute("mod", ctx.target, ctx.room, nil, ctx.admin)
    assert muted?(ctx.room, ctx.target)
  end

  test "timeout sets the peer muted in the media engine", ctx do
    with_media(ctx)
    assert :ok = Moderation.timeout("mod", ctx.target, ctx.room, 60, ctx.admin)
    assert muted?(ctx.room, ctx.target)
  end

  # The duration comes from the request body as it was sent. Refusing it after
  # the mute would leave the user muted with nothing set to end it.
  test "a duration that is not a positive whole number is refused, and nobody is muted", ctx do
    with_media(ctx)

    for bad <- ["300", 0, -5, 1.5, true] do
      assert {:error, :invalid_duration} =
               Moderation.mute("mod", ctx.target, ctx.room, bad, ctx.admin)

      assert {:error, :invalid_duration} =
               Moderation.timeout("mod", ctx.target, ctx.room, bad, ctx.admin)

      assert {:error, :invalid_duration} =
               Moderation.ban("mod", ctx.target, "a-server", "reason", bad, ctx.admin)
    end

    refute muted?(ctx.room, ctx.target)
  end

  # In a peer-to-peer room the server carries no audio, so it cannot mute.
  # Saying it did would be worse than refusing.
  test "mute and timeout refuse when the server carries no audio for the user", ctx do
    Phoenix.PubSub.subscribe(Burble.PubSub, "room:#{ctx.room}")

    assert {:error, :no_media_session} =
             Moderation.mute("mod", ctx.target, ctx.room, 60, ctx.admin)

    assert {:error, :no_media_session} =
             Moderation.timeout("mod", ctx.target, ctx.room, 60, ctx.admin)

    refute_receive {:moderation, _, _}, 50
  end
end
