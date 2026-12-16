defmodule SixnetAccounts.Control.Answer do
  @moduledoc """
  What the control API answered: a status, the name of the error if it is one,
  and the decoded body.

  `body` is `nil` when the answer was not a JSON object, which nothing the
  control API sends is. A proxy's own error page looks like that.
  """

  @enforce_keys [:status]
  defstruct [:status, :error, :body]

  @type t :: %__MODULE__{status: pos_integer(), error: String.t() | nil, body: map() | nil}

  @spec read(pos_integer(), term()) :: t()
  def read(status, body) do
    case is_binary(body) && Jason.decode(body) do
      {:ok, %{} = object} -> %__MODULE__{status: status, error: name(object), body: object}
      _not_an_object -> %__MODULE__{status: status}
    end
  end

  defp name(%{"error" => error}) when is_binary(error), do: error
  defp name(_object), do: nil

  @doc "What is kept of it with a command: never the body, which may say more than we need."
  @spec summary(t()) :: map()
  def summary(%__MODULE__{} = answer), do: %{"status" => answer.status, "error" => answer.error}
end
