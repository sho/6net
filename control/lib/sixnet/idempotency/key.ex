defmodule Sixnet.Idempotency.Key do
  @moduledoc "A tenant's idempotency key and the response it stands for. See `Sixnet.Idempotency`."

  use Sixnet.Schema

  schema "idempotency_keys" do
    field :tenant_id, :binary_id
    field :key, :string
    field :fingerprint, :binary
    field :response_status, :integer
    field :response_body, Sixnet.EncryptedString, redact: true
    field :claimed_at, :utc_datetime_usec

    timestamps()
  end
end
