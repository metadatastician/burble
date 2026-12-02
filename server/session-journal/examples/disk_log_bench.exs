# SPDX-License-Identifier: MPL-2.0
[mode, path] = System.argv()
start = System.monotonic_time(:microsecond)

case :disk_log.open(name: :bench, file: String.to_charlist(path)) do
  {:ok, :bench} -> :ok
  {:repaired, :bench, _, {:badbytes, 0}} -> :ok
end

if mode == "read" do
  fetch = fn fetch, pos, acc ->
    case :disk_log.chunk(:bench, pos) do
      :eof -> acc
      {next, terms} -> fetch.(fetch, next, acc ++ terms)
    end
  end

  expected = for i <- 0..255, do: {i, :binary.copy("A", 1024)}
  ^expected = fetch.(fetch, :start, [])
else
  for i <- 0..255 do
    :ok = :disk_log.log(:bench, {i, :binary.copy("A", 1024)})
    :ok = :disk_log.sync(:bench)
  end
end

IO.puts("disk_log #{mode} #{System.monotonic_time(:microsecond) - start} us")
:erlang.halt(0, [{:flush, false}])
