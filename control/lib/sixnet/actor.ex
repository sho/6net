defmodule Sixnet.Actor do
  @moduledoc """
  Who asked for a change, as 6net records it.

  6net does not know its clients' users. A client says who is acting in its
  own terms — a kind, an id that is opaque here, and a name to show — and the
  ledgers keep that as a snapshot beside each event. The display name is what
  the actor was called when they acted, and stays that way.

  `correlation_id` and `causation_id` tie an event to the request that caused
  it, where the client knew and passed them.

  `detail` is anything else the client wants kept with the event. It is stored
  as given and never interpreted.
  """

  @enforce_keys [:kind]
  defstruct [:kind, :id, :display, :correlation_id, :causation_id, detail: %{}]

  @type t :: %__MODULE__{
          kind: String.t(),
          id: String.t() | nil,
          display: String.t() | nil,
          correlation_id: String.t() | nil,
          causation_id: String.t() | nil,
          detail: map()
        }

  @doc """
  Builds an actor. `kind` is required; an id is stored as a string.

      Actor.new("user", id: user.id, display: "Ada")
      Actor.new("system", display: "expiry sweep")
  """
  @spec new(String.t() | atom(), keyword()) :: t()
  def new(kind, opts \\ []) when is_binary(kind) or is_atom(kind) do
    %__MODULE__{
      kind: to_string(kind),
      id: opts |> Keyword.get(:id) |> stringify(),
      display: Keyword.get(opts, :display),
      correlation_id: Keyword.get(opts, :correlation_id),
      causation_id: Keyword.get(opts, :causation_id),
      detail: Keyword.get(opts, :detail, %{})
    }
  end

  @doc "The map a ledger stores in its actor blob column."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = actor) do
    %{
      "kind" => actor.kind,
      "id" => actor.id,
      "display" => actor.display,
      "detail" => actor.detail
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == %{} end)
    |> Map.new()
  end

  defp stringify(nil), do: nil
  defp stringify(id), do: to_string(id)
end
