# SPDX-License-Identifier: MPL-2.0
#
# Tests that a kicked or banned user loses their live channels, not only their
# place in the participant list.

defmodule BurbleWeb.Channels.KickTest do
  use ExUnit.Case, async: false
  use Phoenix.ChannelTest

  import Burble.TestHelpers, only: [generate_room_id: 0, generate_user_id: 0]

  alias Burble.Media.E2EE
  alias Burble.Moderation
  alias Burble.Moderation.Bans
  alias Burble.Permissions
  alias Burble.Rooms.{Room, RoomManager}
  alias BurbleWeb.{RoomChannel, SignalingChannel}

  @endpoint BurbleWeb.Endpoint

  defmodule LateStore do
    def list_bans, do: {:ok, Application.get_env(:burble, :late_bans)}
  end

  setup do
    Process.flag(:trap_exit, true)

    %{
      room: generate_room_id(),
      target: generate_user_id(),
      other: generate_user_id(),
      admin: Permissions.role_template(:admin)
    }
  end

  defp connect_to(channel, topic, user) do
    BurbleWeb.UserSocket
    |> socket(user, %{user_id: user, display_name: "U", is_guest: false})
    |> subscribe_and_join(channel, topic, %{})
  end

  defp room(ctx, user), do: connect_to(RoomChannel, "room:#{ctx.room}", user)
  defp signaling(ctx, user), do: connect_to(SignalingChannel, "signaling:#{ctx.room}", user)

  test "a kick closes the user's channels and nobody else's", ctx do
    {:ok, _, target} = room(ctx, ctx.target)
    {:ok, _, target_signal} = signaling(ctx, ctx.target)
    {:ok, _, other} = room(ctx, ctx.other)
    {:ok, _, other_signal} = signaling(ctx, ctx.other)
    key = push(target, "e2ee_register_key", %{"public_key" => Base.encode64(<<1::256>>)})
    assert_reply(key, :ok, %{})
    refs = for c <- [target, target_signal], do: Process.monitor(c.channel_pid)

    :ok = Moderation.kick("mod", ctx.target, ctx.room, "spam", ctx.admin)

    assert_push("kicked", %{reason: "spam"})
    for ref <- refs, do: assert_receive({:DOWN, ^ref, _, _, {:shutdown, :kicked}}, 1_000)
    for c <- [other, other_signal], do: assert(:sys.get_state(c.channel_pid))

    # Their public key went with them. They were the only one with a key, so
    # the coordinator has dropped the room.
    assert {:error, :no_room} = E2EE.key_set(ctx.room)
  end

  test "a kicked user can come back", ctx do
    {:ok, _, target} = room(ctx, ctx.target)
    ref = Process.monitor(target.channel_pid)
    :ok = Moderation.kick("mod", ctx.target, ctx.room, "spam", ctx.admin)
    assert_receive {:DOWN, ^ref, _, _, _}, 1_000
    assert {:ok, _, _} = room(ctx, ctx.target)
  end

  test "a ban closes the user's channel and refuses both kinds from then on", ctx do
    {:ok, _, _} = room(ctx, ctx.other)
    {:ok, _, target} = room(ctx, ctx.target)
    ref = Process.monitor(target.channel_pid)

    {:ok, _} = Moderation.ban("mod", ctx.target, "default", "spam", nil, ctx.admin)
    on_exit(fn -> Moderation.unban("mod", ctx.target, "default", ctx.admin) end)

    assert_receive {:DOWN, ^ref, _, _, {:shutdown, :kicked}}, 1_000
    assert {:error, %{reason: :banned}} = room(ctx, ctx.target)
    assert {:error, %{reason: "unauthorized"}} = signaling(ctx, ctx.target)
  end

  test "a ban also closes call setup for a user who never joined the room", ctx do
    {:ok, _, _} = room(ctx, ctx.other)
    {:ok, _, target} = signaling(ctx, ctx.target)
    {:ok, _, other} = signaling(ctx, ctx.other)
    ref = Process.monitor(target.channel_pid)

    {:ok, _} = Moderation.ban("mod", ctx.target, "default", "spam", nil, ctx.admin)
    on_exit(fn -> Moderation.unban("mod", ctx.target, "default", ctx.admin) end)

    assert_receive {:DOWN, ^ref, _, _, {:shutdown, :kicked}}, 1_000
    assert :sys.get_state(other.channel_pid)
  end

  test "bans that load late remove the users who came in meanwhile, and only them", ctx do
    server = "srv-" <> ctx.room

    ban = %{
      user_id: ctx.target,
      server_id: server,
      reason: "spam",
      banned_by: "mod",
      banned_at: DateTime.utc_now(),
      expires_at: nil
    }

    signaller = generate_user_id()
    {:ok, _} = RoomManager.start_room(ctx.room, server_id: server)
    {:ok, _, target} = room(ctx, ctx.target)
    {:ok, _, other} = room(ctx, ctx.other)
    # Only setting up a call, not in the room.
    {:ok, _, setup} = signaling(ctx, signaller)
    {:ok, _, other_setup} = signaling(ctx, ctx.other)
    refs = for c <- [target, setup], do: Process.monitor(c.channel_pid)

    env = Application.get_env(:burble, Bans)
    Application.put_env(:burble, :late_bans, [ban, %{ban | user_id: signaller}])
    Application.put_env(:burble, Bans, store: LateStore)

    on_exit(fn ->
      Application.put_env(:burble, Bans, env)
      Application.delete_env(:burble, :late_bans)
    end)

    send(Bans, :load)

    for ref <- refs, do: assert_receive({:DOWN, ^ref, _, _, {:shutdown, :kicked}}, 1_000)
    for c <- [other, other_setup], do: assert(:sys.get_state(c.channel_pid))
    {:ok, state} = Room.get_state(ctx.room)
    assert Map.keys(state.participants) == [ctx.other]
  end
end
