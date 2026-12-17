defmodule SixnetAccounts.Control.Command do
  @moduledoc """
  One change to be made in the control API, written in the transaction that
  made it here.

    * `queued` - not sent;
    * `unanswered` - sent, and it is not known whether it took effect;
    * `waiting` - refused, and will be tried again;
    * `delivered` - in force there;
    * `refused` - refused for good, and the lane went on;
    * `cancelled` - no longer wanted, or replaced.
  """

  use SixnetAccounts.Schema

  @unfinished [:queued, :unanswered, :waiting]

  schema "control_commands" do
    field :lane, Ecto.UUID
    field :seq, :integer

    field :kind, Ecto.Enum,
      values: [
        :put_network,
        :add_member,
        :remove_member,
        :close_network,
        :remove_device,
        :share_port,
        :unshare_port,
        :remove_person
      ]

    field :org_id, :binary_id
    field :account_id, :binary_id
    field :actor, :map
    field :body, :map

    field :state, Ecto.Enum,
      values: @unfinished ++ [:delivered, :refused, :cancelled],
      default: :queued

    field :key_epoch, :integer, default: 0
    field :reconciling, :boolean, default: false
    field :lost_answer, :boolean, default: false
    field :attempts, :integer, default: 0
    field :next_attempt_at, :utc_datetime_usec
    field :first_sent_at, :utc_datetime_usec
    field :last_sent_at, :utc_datetime_usec
    field :last_ended_at, :utc_datetime_usec
    field :last_answer, :map
    field :delivered_at, :utc_datetime_usec

    timestamps()
  end

  @doc "The states of a command that still has something to do."
  def unfinished, do: @unfinished

  @doc "The kinds that take something away, which must not be late."
  def removals,
    do: [:remove_member, :close_network, :remove_device, :unshare_port, :remove_person]
end
