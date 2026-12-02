# SPDX-License-Identifier: MPL-2.0
defmodule Burble.Sessions.JournalBackend do
  @moduledoc "Exclusive local journal with atomic, recoverable batch commits."
  @callback open!(Path.t()) :: term()
  @callback get!(term(), String.t()) :: term()
  @callback commit!(term(), map()) :: :ok
end

defmodule Burble.Sessions.RedbJournal do
  @behaviour Burble.Sessions.JournalBackend
  @moduledoc "Length-framed, out-of-VM storage port. An uncertain commit stops the journal."
  @impl true
  def open!(directory) do
    directory = Path.expand(directory)

    with {:ok, %{type: :directory, mode: mode}} <- File.lstat(directory),
         0 <- Bitwise.band(mode, 0o077) do
      executable = Path.join(:code.priv_dir(:burble), "burble-session-journal")

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          {:packet, 4},
          {:args, [Path.join(directory, "session.redb")]}
        ])

      %{"ready" => 1} = receive_reply(port)
      port
    else
      _ -> raise "use an existing, operator-only directory for the session journal (0700)"
    end
  end

  @impl true
  def get!(port, key), do: request(port, %{op: "get", key: key})
  @impl true
  def commit!(port, values) do
    true = request(port, %{op: "commit", values: values})
    :ok
  end

  defp request(port, message) do
    true = Port.command(port, Jason.encode!(message))
    receive_reply(port)
  end

  defp receive_reply(port) do
    receive do
      {^port, {:data, data}} -> Jason.decode!(data)
      {^port, {:exit_status, _}} -> raise "session journal stopped; durable outcome needs replay"
    after
      5_000 -> raise "session journal timed out; durable outcome needs replay"
    end
  end
end
