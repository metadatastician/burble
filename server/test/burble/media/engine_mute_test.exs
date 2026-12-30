# SPDX-License-Identifier: MPL-2.0
#
# Tests for server-side mute in Burble.Media.Engine: what a muted peer's audio
# does, and what happens when a timed mute runs out.

defmodule Burble.Media.EngineMuteTest do
  use ExUnit.Case, async: false

  import Burble.TestHelpers, only: [generate_room_id: 0, generate_user_id: 0]

  alias Burble.Media.Engine

  setup do
    room = generate_room_id()
    speaker = generate_user_id()
    listener = generate_user_id()
    {:ok, _} = Engine.create_room_session(room)
    # The speaker is a real peer. The listener is only a session entry, so that
    # this test process can stand in for its Peer and see what is forwarded.
    {:ok, _} = Engine.add_peer(room, speaker)

    :sys.replace_state(Engine, fn state ->
      put_in(state, [:sessions, room, :peers, listener], %{id: listener, muted: false})
    end)

    {:ok, _} = Registry.register(Burble.PeerRegistry, listener, nil)
    on_exit(fn -> Engine.destroy_room_session(room) end)
    %{room: room, speaker: speaker}
  end

  defp muted?(room, user),
    do: get_in(:sys.get_state(Engine), [:sessions, room, :peers, user, :muted])

  test "audio from a muted peer is not forwarded, and is again once unmuted", ctx do
    Engine.distribute_rtp(ctx.room, ctx.speaker, "before")
    assert_receive {:"$gen_cast", {:forward_rtp, _, "before"}}

    :ok = Engine.set_peer_audio(ctx.room, ctx.speaker, muted: true)
    Engine.distribute_rtp(ctx.room, ctx.speaker, "while muted")
    :sys.get_state(Engine)
    refute_received {:"$gen_cast", {:forward_rtp, _, "while muted"}}

    :ok = Engine.set_peer_audio(ctx.room, ctx.speaker, muted: false)
    Engine.distribute_rtp(ctx.room, ctx.speaker, "after")
    assert_receive {:"$gen_cast", {:forward_rtp, _, "after"}}
  end

  test "a timed mute running out unmutes the peer and leaves the engine alive", ctx do
    engine = Process.whereis(Engine)
    Phoenix.PubSub.subscribe(Burble.PubSub, "room:#{ctx.room}")
    :ok = Engine.set_peer_audio(ctx.room, ctx.speaker, muted: true)

    send(engine, {:auto_unmute, ctx.speaker, ctx.room})

    speaker = ctx.speaker
    assert_receive {:moderation, :unmuted, %{target_id: ^speaker}}, 1_000
    assert Process.whereis(Engine) == engine
    assert muted?(ctx.room, ctx.speaker) == false
  end

  test "a timed mute running out after the peer left changes nothing", ctx do
    engine = Process.whereis(Engine)
    before = :sys.get_state(engine)

    send(engine, {:auto_unmute, "gone", ctx.room})

    assert :sys.get_state(engine) == before
  end
end
