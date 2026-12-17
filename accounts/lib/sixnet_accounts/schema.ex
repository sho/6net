defmodule SixnetAccounts.Schema do
  @moduledoc "What every schema here shares: UUIDv7 ids and microsecond UTC times."

  defmacro __using__(_opts) do
    quote do
      use Ecto.Schema

      @primary_key {:id, Ecto.UUID, autogenerate: {UUIDv7, :generate, []}}
      @foreign_key_type :binary_id
      @timestamps_opts [type: :utc_datetime_usec]

      @type t :: %__MODULE__{}
    end
  end
end
