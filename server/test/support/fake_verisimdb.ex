# SPDX-License-Identifier: MPL-2.0
#
# A stand-in for VeriSimDB: the part of its HTTP API that Burble.Store calls,
# kept in memory. It is not VeriSimDB, and its text search is a plain
# substring match, so it shows that Burble asks correctly, not that the real
# database answers the same way.

defmodule Burble.FakeVeriSimDB do
  use Plug.Router

  plug(:match)
  plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
  plug(:dispatch)

  @doc "Start it for one test and point the running Burble.Store at it."
  def use_for_test do
    ExUnit.Callbacks.start_supervised!(%{
      id: __MODULE__,
      start: {Agent, :start_link, [fn -> %{} end, [name: __MODULE__]]}
    })

    web =
      ExUnit.Callbacks.start_supervised!({Bandit, plug: __MODULE__, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    {:ok, client} = VeriSimClient.new("http://127.0.0.1:#{port}", auth: :none, timeout: 2_000)
    old = :sys.get_state(Burble.Store)
    :sys.replace_state(Burble.Store, &Map.put(&1, :client, client))
    ExUnit.Callbacks.on_exit(fn -> :sys.replace_state(Burble.Store, fn _ -> old end) end)
    :ok
  end

  @doc "Make every request fail (`true`) or work again."
  def break(broken?), do: Agent.update(__MODULE__, &Map.put(&1, :broken, broken?))

  post "/api/v1/octads" do
    id = "o#{System.unique_integer([:positive])}"
    respond(conn, 201, fn all -> {Map.put(conn.body_params, "id", id), &Map.put(all, id, &1)} end)
  end

  get "/api/v1/octads/:id" do
    respond(conn, 200, fn all -> {all[id], fn _ -> all end} end)
  end

  put "/api/v1/octads/:id" do
    respond(conn, 200, fn all ->
      {all[id] && Map.merge(all[id], conn.body_params), &Map.put(all, id, &1)}
    end)
  end

  delete "/api/v1/octads/:id" do
    respond(conn, 200, fn all -> {all[id], fn _ -> Map.delete(all, id) end} end)
  end

  get "/api/v1/search/text" do
    %{"q" => q, "limit" => limit} = fetch_query_params(conn).query_params

    respond(conn, 200, fn all ->
      found = for({id, %{"name" => name} = o} when is_binary(id) <- all, name =~ q, do: o)
      {Enum.take(found, String.to_integer(limit)), fn _ -> all end}
    end)
  end

  match(_, do: send_resp(conn, 404, ""))

  # `fun` gets the records and returns the body and how to store it. A nil body
  # is a missing record.
  defp respond(conn, status, fun) do
    {status, body} =
      Agent.get_and_update(__MODULE__, fn all ->
        case !all[:broken] && fun.(all) do
          # 400 and not 500: the client retries a 500 for seconds.
          false -> {{400, %{error: "broken for a test"}}, all}
          {nil, _} -> {{404, %{error: "no such octad"}}, all}
          {body, store} -> {{status, body}, store.(body)}
        end
      end)

    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
