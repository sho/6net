defmodule Sixnet.Subjects.Subject do
  @moduledoc """
  Something a node can belong to: a machine, a person or a runtime. A fourth
  kind, a computer, is a guest a client runs on one of its own hosts; a
  machine made for it carries its id.

  6net does not know what these are to the client. It keeps what it needs to
  place a node and to stop placing it: an id the client chose, the kind, the
  network, a label to build the node's name from, and when the client removed
  it. A computer also carries the runner it is placed on, once placed, and is
  live until the client removes it; only a computer has one. One dedicated to a job says so in its `purpose`, which is
  fixed when it is made; `site_runtime` is the only one
  (`Sixnet.Overlay.ComputerNodes.site_runtime/1`).

  A machine, a runtime or a computer belongs to one network. A person belongs to none
  here; the networks a person is in are their `Sixnet.Subjects.Membership`s.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network

  @kinds ~w(machine user runtime computer)
  @purposes ~w(site_runtime)

  @primary_key {:id, Ecto.UUID, autogenerate: false}

  schema "subjects" do
    field :kind, :string
    field :label, :string
    field :handle, :string
    field :removed_at, :utc_datetime_usec
    # On a machine: the computer it was made for. Not a foreign key, so a
    # machine may arrive before its computer.
    field :computer_id, Ecto.UUID
    # On a computer: the id of the runner it is placed on, once placed.
    field :runner, :string
    # On a computer: what it is dedicated to, or nil.
    field :purpose, :string
    # The client that pushed it. Nil for subjects the service made itself.
    field :tenant_id, :binary_id

    belongs_to :organization, Network

    timestamps()
  end

  @doc "Every valid kind."
  def kinds, do: @kinds

  @doc false
  def changeset(subject, attrs) do
    subject
    |> cast(attrs, [
      :id,
      :kind,
      :label,
      :handle,
      :organization_id,
      :removed_at,
      :computer_id,
      :runner,
      :purpose,
      :tenant_id
    ])
    |> normalize_handle()
    |> validate_required([:id, :kind])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:purpose, @purposes)
    |> validate_length(:handle, max: 255)
    |> validate_purpose()
    |> validate_runner()
    |> validate_network()
    |> unique_constraint(:handle, name: :subjects_tenant_handle_live_index)
    |> foreign_key_constraint(:organization_id)
  end

  defp normalize_handle(changeset) do
    case get_change(changeset, :handle) do
      nil ->
        changeset

      handle when is_binary(handle) ->
        trimmed = handle |> String.trim() |> String.downcase()
        put_change(changeset, :handle, if(trimmed == "", do: nil, else: trimmed))
    end
  end

  defp validate_purpose(changeset) do
    if get_field(changeset, :purpose) && get_field(changeset, :kind) != "computer",
      do: add_error(changeset, :purpose, "is a computer's alone"),
      else: changeset
  end

  defp validate_runner(changeset) do
    if get_field(changeset, :runner) && get_field(changeset, :kind) != "computer",
      do: add_error(changeset, :runner, "is a computer's alone"),
      else: changeset
  end

  defp validate_network(changeset) do
    case {get_field(changeset, :kind), get_field(changeset, :organization_id)} do
      {"user", nil} ->
        changeset

      {"user", _id} ->
        add_error(changeset, :organization_id, "a person belongs to no one network")

      {_kind, nil} ->
        add_error(changeset, :organization_id, "can't be blank")

      {_kind, _id} ->
        changeset
    end
  end
end
