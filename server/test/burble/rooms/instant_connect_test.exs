# SPDX-License-Identifier: MPL-2.0
#
# Tests that the application runs Burble.Rooms.InstantConnect. Its HTTP routes
# (`/join/:code`) call it by name and exited when nothing had started it.

defmodule Burble.Rooms.InstantConnectTest do
  use ExUnit.Case, async: false

  import Burble.TestHelpers, only: [generate_room_id: 0]

  alias Burble.Rooms.{InstantConnect, Room}

  test "is supervised by the application" do
    ids = Burble.Supervisor |> Supervisor.which_children() |> Enum.map(&elem(&1, 0))
    assert InstantConnect in ids
  end

  test "an unknown code is refused" do
    assert {:error, :not_found} = InstantConnect.lookup("NOSUCH22")
  end

  test "a redeemed code puts the user in the room, once" do
    room = generate_room_id()

    {:ok, token} =
      InstantConnect.create_token("host", room_id: room, requires_confirmation: false)

    assert {:ok, ^room} = InstantConnect.redeem(token.code, "guest", "Guest")
    assert {:ok, %{participants: %{"guest" => _}}} = Room.get_state(room)
    assert {:error, :exhausted} = InstantConnect.redeem(token.code, "second", "Second")
  end
end
