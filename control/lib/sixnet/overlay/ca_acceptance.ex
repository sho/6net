defmodule Sixnet.Overlay.CAAcceptance do
  @moduledoc """
  A node an operator has accepted as one that will not say whether it dropped
  a retired root, and the reason they gave.

  A retirement is finished when no node still verifies with the retired root.
  A node whose client says what it trusts answers that itself. One that says
  nothing cannot, and there are two ways to settle it: remove the node, or
  write down here why it is safe to stop waiting for it
  (`Sixnet.Overlay.CARotation.accept/3`). Nothing is inferred: a node that
  says nothing is never counted as done because its document was rendered.

  **It settles silence and nothing else.** If the node later says what it
  trusts, what it says is what counts, and this row is not read.

  Not a ledger. One row per root and node, overwritten when a reason is given
  again, and gone with the node.
  """

  use Ecto.Schema

  alias Sixnet.Overlay.Node

  @primary_key false
  schema "overlay_ca_acceptances" do
    field :root, :string, primary_key: true
    belongs_to :node, Node, type: :binary_id, primary_key: true
    field :reason, :string
    field :at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
