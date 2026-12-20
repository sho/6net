defmodule Sixnet.Import.Gentility.Source do
  @moduledoc """
  The database the import reads: one connection, one snapshot, no writes.

  `SOURCE_DATABASE_URL` and `SOURCE_CLOAK_KEY` come from the environment and
  from nowhere else. An argument can be read by anyone who can list processes,
  so there is no option for either. `SOURCE_ECTO_IPV6=true` connects over IPv6.

  Everything is read in one `REPEATABLE READ READ ONLY` transaction, so every
  table is from the same instant and Postgres itself refuses a write.
  """

  alias Cloak.Ciphers.AES.GCM
  alias Sixnet.Import.Gentility.Error

  @tag "AES.GCM.V1"
  @batch 500

  @derive {Inspect, only: []}
  @enforce_keys [:conn, :key]
  defstruct [:conn, :key]

  @type t :: %__MODULE__{conn: DBConnection.conn(), key: binary()}

  @doc "Runs `fun` with the source, in one read-only snapshot of it."
  @spec snapshot((t() -> result)) :: result when result: var
  def snapshot(fun) when is_function(fun, 1) do
    key = key()
    {:ok, pool} = Postgrex.start_link(connection())

    try do
      {:ok, result} =
        Postgrex.transaction(
          pool,
          fn conn ->
            Postgrex.query!(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", [])
            fun.(%__MODULE__{conn: conn, key: key})
          end,
          timeout: :infinity
        )

      result
    after
      GenServer.stop(pool)
    end
  end

  @doc "A query's rows."
  @spec rows(t(), iodata(), list()) :: [list()]
  def rows(%__MODULE__{conn: conn}, sql, params \\ []),
    do: Postgrex.query!(conn, sql, params, timeout: :infinity).rows

  @doc "Folds over a query's rows in batches, without holding them all."
  @spec reduce(t(), iodata(), acc, ([list()], acc -> acc)) :: acc when acc: var
  def reduce(%__MODULE__{conn: conn}, sql, acc, fun) do
    conn
    |> Postgrex.stream(IO.iodata_to_binary(sql), [], max_rows: @batch, timeout: :infinity)
    |> Enum.reduce(acc, fn %Postgrex.Result{rows: rows}, acc -> fun.(rows, acc) end)
  end

  @doc "Opens a value Gentility encrypted. `:error` for one this key does not open."
  @spec decrypt(t(), binary()) :: {:ok, binary()} | :error
  def decrypt(%__MODULE__{key: key}, ciphertext) do
    opts = [tag: @tag, key: key]

    with true <- GCM.can_decrypt?(ciphertext, opts),
         {:ok, plaintext} when is_binary(plaintext) <- GCM.decrypt(ciphertext, opts) do
      {:ok, plaintext}
    else
      _not_opened -> :error
    end
  end

  defp key do
    with {:ok, key} <- Base.decode64(env!("SOURCE_CLOAK_KEY")),
         32 <- byte_size(key) do
      key
    else
      _other -> raise Error, "SOURCE_CLOAK_KEY is not 32 bytes in base64"
    end
  end

  defp connection do
    url = env!("SOURCE_DATABASE_URL")

    # The parser's own error quotes the whole URL, password included.
    parsed =
      try do
        Ecto.Repo.Supervisor.parse_url(url)
      rescue
        _error -> raise Error, "SOURCE_DATABASE_URL is not a database URL"
      end

    ipv6? = System.get_env("SOURCE_ECTO_IPV6") in ~w(true 1)

    parsed
    |> Keyword.drop([:scheme, :pool_size])
    |> Keyword.merge(
      pool_size: 1,
      # How long the first query waits for the connection before it fails.
      queue_target: 10_000,
      queue_interval: 10_000,
      socket_options: if(ipv6?, do: [:inet6], else: [])
    )
  end

  defp env!(name) do
    case System.get_env(name) do
      value when value in [nil, ""] -> raise Error, "#{name} is not set"
      value -> value
    end
  end
end
