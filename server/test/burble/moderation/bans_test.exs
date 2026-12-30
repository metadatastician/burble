# SPDX-License-Identifier: MPL-2.0
#
# Tests for bans: that they keep a user out by every way in, and what is left
# of them after a restart, with the store up and with it down.

defmodule Burble.Moderation.BansTest do
  use ExUnit.Case, async: false

  import Burble.TestHelpers, only: [generate_room_id: 0, generate_user_id: 0]

  alias Burble.Moderation
  alias Burble.Moderation.Bans
  alias Burble.Permissions
  alias Burble.Rooms.{InstantConnect, Room, RoomManager}

  # Speaks the part of VeriSimDB's HTTP API that Burble.Store uses for bans.
  defmodule FakeVeriSimDB do
    use Plug.Router
    plug(:match)
    plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
    plug(:dispatch)

    post "/api/v1/octads" do
      octad = Map.put(conn.body_params, "id", "o#{System.unique_integer([:positive])}")
      Agent.update(__MODULE__, &[octad | &1])
      reply(conn, 201, octad)
    end

    get "/api/v1/search/text" do
      %{"q" => q, "limit" => limit} = fetch_query_params(conn).query_params
      found = Agent.get(__MODULE__, &Enum.filter(&1, fn o -> o["name"] =~ q end))
      reply(conn, 200, Enum.take(found, String.to_integer(limit)))
    end

    delete "/api/v1/octads/:id" do
      Agent.update(__MODULE__, &Enum.reject(&1, fn o -> o["id"] == id end))
      send_resp(conn, 204, "")
    end

    match(_, do: send_resp(conn, 404, ""))

    defp reply(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end

  defmodule DownStore do
    def save_ban(_), do: exit(:noproc)
    def delete_ban(_, _), do: {:error, :down}
    def list_bans, do: {:error, :down}
  end

  # Reads the bans, then holds the answer until told to hand it over.
  defmodule SlowLoad do
    def save_ban(ban), do: Burble.Store.save_ban(ban)
    def delete_ban(server_id, user_id), do: Burble.Store.delete_ban(server_id, user_id)

    def list_bans do
      answer = Burble.Store.list_bans()
      send(Application.get_env(:burble, :bans_test_pid), {:loading, self()})

      receive do
        :go -> answer
      after
        2_000 -> raise "not released"
      end
    end
  end

  # The lock is held by whoever is lifting the ban while the new one is made.
  defmodule SlowDelete do
    def save_ban(ban), do: Burble.Store.save_ban(ban)
    def list_bans, do: Burble.Store.list_bans()

    def delete_ban(server_id, user_id) do
      test = Application.get_env(:burble, :bans_test_pid)
      send(test, {:deleting, self()})

      receive do
        :go -> :ok
      after
        2_000 -> raise "not released"
      end

      Burble.Store.delete_ban(server_id, user_id)
    end
  end

  setup do
    env = Application.get_env(:burble, Bans)
    on_exit(fn -> Application.put_env(:burble, Bans, env) end)

    server = "srv-" <> generate_room_id()
    room = generate_room_id()
    {:ok, _} = RoomManager.start_room(room, server_id: server)

    %{
      server: server,
      room: room,
      user: generate_user_id(),
      admin: Permissions.role_template(:admin)
    }
  end

  defp use_store(store), do: Application.put_env(:burble, Bans, store: store, load_retry_ms: 20)

  defp use_fake_database(_ctx) do
    start_supervised!(%{
      id: :octads,
      start: {Agent, :start_link, [fn -> [] end, [name: FakeVeriSimDB]]}
    })

    web = start_supervised!({Bandit, plug: FakeVeriSimDB, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    {:ok, client} = VeriSimClient.new("http://127.0.0.1:#{port}", auth: :none, timeout: 2_000)
    old = :sys.get_state(Burble.Store)
    :sys.replace_state(Burble.Store, &Map.put(&1, :client, client))
    on_exit(fn -> :sys.replace_state(Burble.Store, fn _ -> old end) end)
    use_store(Burble.Store)
    :ok
  end

  # Stop and start the ban list through its supervisor, as a server restart
  # would. Returns once it has tried to read the store.
  defp restart_bans do
    :ok = Supervisor.terminate_child(Burble.Supervisor, Bans)
    {:ok, _} = Supervisor.restart_child(Burble.Supervisor, Bans)
    :sys.get_state(Bans)
  end

  defp wait_until(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition not met in time")
      true -> Process.sleep(5) && wait_until(check, tries - 1)
    end
  end

  defp join(ctx), do: RoomManager.join(ctx.room, ctx.user, %{display_name: "U"})

  defp ban(ctx, duration \\ nil),
    do: Moderation.ban("mod", ctx.user, ctx.server, "reason", duration, ctx.admin)

  describe "a banned user" do
    test "cannot join a room of that server, and can again once unbanned", ctx do
      assert {:ok, %{user_id: _}} = ban(ctx)
      assert {:error, :banned} = join(ctx)
      assert :ok = Moderation.unban("mod", ctx.user, ctx.server, ctx.admin)
      assert {:ok, _} = join(ctx)
    end

    test "can still join another server's rooms", ctx do
      {:ok, _} = ban(ctx)
      other = generate_room_id()
      {:ok, _} = RoomManager.start_room(other, server_id: "another")
      assert {:ok, _} = RoomManager.join(other, ctx.user, %{display_name: "U"})
    end

    test "is removed from the room they are in", ctx do
      {:ok, _} = join(ctx)
      {:ok, _} = ban(ctx)
      assert {:ok, %{participant_count: 0}} = Room.get_state(ctx.room)
    end

    test "cannot come in on an invite code", ctx do
      {:ok, _} = ban(ctx)

      {:ok, token} =
        InstantConnect.create_token("host", room_id: ctx.room, requires_confirmation: false)

      assert {:error, _} = InstantConnect.redeem(token.code, ctx.user, "U")
      assert {:ok, %{participant_count: 0}} = Room.get_state(ctx.room)
    end
  end

  test "a banned user cannot be moved in, and stays where they were", ctx do
    {:ok, _} = ban(ctx)
    from = generate_room_id()
    {:ok, _} = RoomManager.join(from, ctx.user, %{display_name: "U"})
    Phoenix.PubSub.subscribe(Burble.PubSub, "room:#{ctx.room}")

    assert {:error, :banned} = Moderation.move("mod", ctx.user, from, ctx.room, ctx.admin)
    assert {:ok, %{participant_count: 1}} = Room.get_state(from)
    refute_receive {:moderation, :moved_in, _}, 50
  end

  test "a ban that has run out no longer counts", ctx do
    {:ok, ban} = ban(ctx, 60)
    assert Bans.banned?(ctx.server, ctx.user)
    Bans.add(%{ban | expires_at: DateTime.add(DateTime.utc_now(), -1)})
    refute Bans.banned?(ctx.server, ctx.user)
  end

  test "unban needs the :ban permission", ctx do
    {:ok, _} = ban(ctx)

    assert {:error, :insufficient_permissions} =
             Moderation.unban("mod", ctx.user, ctx.server, MapSet.new())

    assert Bans.banned?(ctx.server, ctx.user)
  end

  describe "with the store up" do
    setup :use_fake_database

    test "a ban outlives a restart, and lifting it does too", ctx do
      assert {:ok, %{saved: true}} = ban(ctx, 3_600)
      restart_bans()
      assert {:error, :banned} = join(ctx)

      assert :ok = Moderation.unban("mod", ctx.user, ctx.server, ctx.admin)
      restart_bans()
      assert {:ok, _} = join(ctx)
    end

    test "after a restart only the newest ban counts", ctx do
      {:ok, permanent} = ban(ctx)
      now = DateTime.utc_now()

      Bans.add(%{
        permanent
        | banned_at: DateTime.add(now, 10),
          expires_at: DateTime.add(now, -1)
      })

      restart_bans()
      refute Bans.banned?(ctx.server, ctx.user)
    end

    # "u1" is a prefix of "u10", and the store searches by text.
    test "unban leaves a user with a longer id banned", ctx do
      longer = ctx.user <> "0"
      {:ok, _} = ban(ctx)
      {:ok, _} = ban(%{ctx | user: longer})
      :ok = Moderation.unban("mod", ctx.user, ctx.server, ctx.admin)
      restart_bans()
      refute Bans.banned?(ctx.server, ctx.user)
      assert Bans.banned?(ctx.server, longer)
    end

    test "a ban lifted while the saved ones are being read does not come back", ctx do
      {:ok, _} = ban(ctx)
      Application.put_env(:burble, :bans_test_pid, self())
      on_exit(fn -> Application.delete_env(:burble, :bans_test_pid) end)
      use_store(SlowLoad)
      :ok = Supervisor.terminate_child(Burble.Supervisor, Bans)
      {:ok, _} = Supervisor.restart_child(Burble.Supervisor, Bans)
      assert_receive {:loading, loader}

      assert :ok = Moderation.unban("mod", ctx.user, ctx.server, ctx.admin)
      send(loader, :go)
      :sys.get_state(Bans)

      refute Bans.banned?(ctx.server, ctx.user)
      # And it can be banned again.
      {:ok, _} = ban(ctx)
      assert Bans.banned?(ctx.server, ctx.user)
    end

    test "a ban made while an older one is being lifted stays, here and in the store", ctx do
      {:ok, _} = ban(ctx)
      Application.put_env(:burble, :bans_test_pid, self())
      on_exit(fn -> Application.delete_env(:burble, :bans_test_pid) end)
      use_store(SlowDelete)

      lift = Task.async(fn -> Moderation.unban("mod", ctx.user, ctx.server, ctx.admin) end)
      assert_receive {:deleting, lifter}
      again = Task.async(fn -> ban(ctx) end)
      # In force at once, without waiting for the other moderator.
      wait_until(fn -> Bans.banned?(ctx.server, ctx.user) end)
      Process.sleep(50)
      send(lifter, :go)

      assert :ok = Task.await(lift)
      assert {:ok, %{saved: true}} = Task.await(again, 10_000)
      assert Bans.banned?(ctx.server, ctx.user)
      use_store(Burble.Store)
      restart_bans()
      assert Bans.banned?(ctx.server, ctx.user)
    end

    test "every saved ban is loaded, however many there are", ctx do
      users = for n <- 1..7, do: "#{ctx.user}-#{n}"
      for user <- users, do: {:ok, _} = ban(%{ctx | user: user})
      # Ask for two at a time, so that the first answers are incomplete.
      assert {:ok, bans} = Burble.Store.list_bans(2)
      assert users -- Enum.map(bans, & &1.user_id) == []
    end
  end

  describe "with the store down" do
    setup do
      use_store(DownStore)
    end

    @tag :capture_log
    test "a ban still holds, says it was not saved, and cannot be half lifted", ctx do
      assert {:ok, %{saved: false}} = ban(ctx)
      assert {:error, :banned} = join(ctx)
      assert {:error, :down} = Moderation.unban("mod", ctx.user, ctx.server, ctx.admin)
      assert {:error, :banned} = join(ctx)
    end
  end

  @tag :capture_log
  test "saved bans are loaded once the store comes back", ctx do
    use_fake_database(ctx)
    {:ok, _} = ban(ctx)
    use_store(DownStore)
    restart_bans()
    refute Bans.banned?(ctx.server, ctx.user)

    use_store(Burble.Store)
    wait_until(fn -> Bans.banned?(ctx.server, ctx.user) end)
  end
end
