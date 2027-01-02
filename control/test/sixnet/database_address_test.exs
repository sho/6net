defmodule Sixnet.DatabaseAddressTest do
  @moduledoc """
  An address that cannot be read is in nothing a command leaves behind: not in
  its output, and not in a crash dump.

  Each is run in an Erlang of its own, as a release's `eval` runs it, because
  the output of a command that ends is written by what ends it.
  """
  # Reads the service's settings, which other tests put.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  @password "s3cretQ9zK"
  @address "ecto://user:#{@password}@db.example"
  @refusal "DATABASE_URL is not an address such as ecto://USER:PASS@HOST/DATABASE"

  for {what, command} <- [
        {"bin/migrate", "Sixnet.Release.migrate()"},
        {"a rollback", "Sixnet.Release.rollback(Sixnet.Repo, 1)"},
        {"a command that starts more than the database", "Sixnet.Release.ca_status()"}
      ] do
    test "#{what} refuses it in its last line, and does not say it", ctx do
      {said, status} = run(unquote(command), ctx)

      refute holds?(said, @password)
      assert status == 1
      assert last_line(said) == "** (RuntimeError) " <> @refusal
      refute File.exists?(dump(ctx))
    end
  end

  test "a start refuses it, and neither its output nor its crash dump has it", ctx do
    # In a process of its own: the script's would end the system before it dumps.
    start =
      "spawn(fn -> Application.ensure_all_started(:sixnet, :permanent) end); " <>
        "Process.sleep(:infinity)"

    {said, status} = run(start, ctx)

    refute holds?(said, @password)
    refute holds?(File.read!(dump(ctx)), @password), "the crash dump has the password"
    assert status == 1
    assert said =~ @refusal
  end

  test "a crash dump that has it is seen to", ctx do
    for before <- ["", "a", "ab"] do
      held = "#{before}#{@password} and more"

      run(
        "held = #{inspect(held)}; spawn(fn -> Process.sleep(:infinity); held end); stop.()",
        ctx
      )

      assert holds?(File.read!(dump(ctx)), @password)
    end
  end

  # The settings are handed over in a file, and read by a process that ends, so
  # that the script itself holds no address for a dump to have.
  defp run(command, ctx) do
    settings = Path.join(ctx.tmp_dir, "settings")
    repo = :sixnet |> Application.fetch_env!(Sixnet.Repo) |> Keyword.put(:url, @address)
    env = :sixnet |> Application.get_all_env() |> Keyword.put(Sixnet.Repo, repo)
    File.write!(settings, :erlang.term_to_binary(sixnet: env))

    script = """
    stop = fn -> Process.sleep(50); :erlang.halt(~c"stopped") end
    put = fn ->
      settings = #{inspect(settings)} |> File.read!() |> :erlang.binary_to_term()
      Application.put_all_env(settings, persistent: true)
    end

    put |> Task.async() |> Task.await()
    #{command}
    """

    System.cmd("elixir", ["--erl", "-logger handle_sasl_reports true", "-e", script],
      env: [
        {"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")},
        {"ERL_CRASH_DUMP", dump(ctx)}
      ],
      stderr_to_stdout: true
    )
  end

  defp last_line(said), do: said |> String.trim() |> String.split("\n") |> List.last()

  defp dump(ctx), do: Path.join(ctx.tmp_dir, "erl_crash.dump")

  # A dump has a binary in base64, so the text is looked for as each of the
  # three things it can be there, by where in the binary it stands.
  defp holds?(written, text) do
    encoded =
      for before <- 0..2 do
        whole = Base.encode64(String.duplicate("\0", before) <> text)
        from = div(before * 8 + 5, 6)
        String.slice(whole, from, div((before + byte_size(text)) * 8, 6) - from)
      end

    String.contains?(written, [text | encoded])
  end
end
