defmodule Sixnet.Schema do
  defmacro __using__(_) do
    quote do
      use Ecto.Schema

      # `:binary_id` does not support `:autogenerate` tuples
      # so we have to use `Ecto.UUID` or `Uniq.UUID` type.
      @primary_key {:id, Ecto.UUID, autogenerate: {UUIDv7, :generate, []}}

      # For foreign keys, we can use either `:binary_id` or UUID types
      @foreign_key_type :binary_id

      # parse timestamps as `DateTime` (for better ISO 8601 serialization)
      @timestamps_opts [type: :utc_datetime_usec]

      # Define a `t()` struct type for every schema so other modules can
      # reference `MySchema.t()` in specs without Dialyzer flagging it as an
      # unknown type. Injected via @before_compile so it lands after the
      # `schema`/struct definition.
      @before_compile Sixnet.Schema
    end
  end

  defmacro __before_compile__(_env) do
    quote do
      @type t :: %__MODULE__{}
    end
  end
end
