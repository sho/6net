defmodule Sixnet.Overlay.LiveFire.ProductionError do
  @moduledoc """
  Raised when a live-fire scenario is asked to run against production.

  It carries the host that decided the refusal, because the operator's next
  move is to look at what this deployment thinks it is serving.
  """

  defexception [:host]

  @type t :: %__MODULE__{host: String.t()}

  @impl Exception
  def message(%__MODULE__{host: host}) do
    "refusing to run a live-fire scenario: this deployment's configured public host is " <>
      "#{inspect(host)}, which is production. There is no flag that reaches production."
  end
end
