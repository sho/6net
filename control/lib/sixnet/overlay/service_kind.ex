defmodule Sixnet.Overlay.ServiceKind do
  @moduledoc """
  A kind of service a tenant defined for itself: a word of its own, bound to
  the answers a service of that kind is given.

  The nine kinds the control plane defines are rows of
  `Sixnet.Overlay.Kinds`' table, in the code. This is a tenant's own
  vocabulary beside them: a `name`, and two of the table's answers.

    * `reach` is who reaches an approved service of the kind: `:open`,
      `:owner` or `:gateway`, as `Sixnet.Overlay.Kinds` says of each.
    * `carry` is `:socket` when the node's connector may hand the service to
      a local socket, and `:none` otherwise. For now `:socket` goes only with
      `reach: :gateway`.
    * `port` is the kind's one port, where it has one.

  A service is not read through this row. When one is declared, the two
  answers are copied into its `declared` event and so onto the service, and
  every reader asks the service (`Sixnet.Overlay.Kinds.reach/1`). So the
  ledger alone says what a service is, and a definition has nothing to change
  under services that exist: it is never edited. `retired_at` stops new
  services of the kind and leaves the ones there are as they were.

  ## The name

  Lower-case letters, digits and `_`, starting with a letter, at most 32
  characters. Never one of the nine: those are the control plane's, and a
  service that names one is answered by the table whatever a tenant has
  defined (`Sixnet.Overlay.Kinds.copied/2`), so a definition under such a
  name could only mislead.

  One definition of a name in a tenant, for good. A retired name is not
  defined again, since services that copied the first definition may still
  stand.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Tenants.Tenant

  @name ~r/\A[a-z][a-z0-9_]{0,31}\z/

  schema "service_kinds" do
    field :name, :string
    field :reach, Ecto.Enum, values: [:open, :owner, :gateway]
    field :carry, Ecto.Enum, values: [:none, :socket]
    field :port, :integer
    field :retired_at, :utc_datetime_usec

    belongs_to :tenant, Tenant

    timestamps()
  end

  @doc "The form of a kind's name."
  @spec name_form() :: Regex.t()
  def name_form, do: @name

  @doc """
  A definition. Each rule here has an error of its own on the field it is
  about, so a caller can say which was broken: `:name` is `"has invalid
  format"`, `"is reserved"` or `"has already been taken"`; `:carry` is
  `"needs reach gateway"`.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = kind, attrs) do
    kind
    |> cast(attrs, [:tenant_id, :name, :reach, :carry, :port])
    |> validate_required([:tenant_id, :name, :reach, :carry])
    |> validate_format(:name, @name)
    |> validate_change(:name, fn :name, name ->
      if match?({:ok, _kind}, Kinds.fetch(name)), do: [name: "is reserved"], else: []
    end)
    |> validate_number(:port, greater_than_or_equal_to: 1, less_than_or_equal_to: 65_535)
    |> socket_is_the_gateways()
    |> unique_constraint(:name, name: :service_kinds_tenant_id_name_index)
    |> check_constraint(:name, name: :service_kinds_name_form, message: "has invalid format")
    |> check_constraint(:carry,
      name: :service_kinds_socket_is_the_gateways,
      message: "needs reach gateway"
    )
  end

  defp socket_is_the_gateways(changeset) do
    case {get_field(changeset, :carry), get_field(changeset, :reach)} do
      {:socket, reach} when reach != :gateway ->
        add_error(changeset, :carry, "needs reach gateway")

      _allowed ->
        changeset
    end
  end

  @doc """
  The kind among the nine that says where a service of this kind may be
  declared, and by whom: `:api` for `:open`, `:ssh` for `:owner` and
  `:vmrunner` for `:gateway`, each the kind of the control plane's own with
  that reach which a node of the tenant's carries. A tenant's kind is never
  declared where its twin may not be (`Sixnet.Overlay.Services`).
  """
  @spec twin(t()) :: :api | :ssh | :vmrunner
  def twin(%__MODULE__{reach: :open}), do: :api
  def twin(%__MODULE__{reach: :owner}), do: :ssh
  def twin(%__MODULE__{reach: :gateway}), do: :vmrunner

  @doc "The words a service of this kind carries, as its `declared` event says them."
  @spec answers(t()) :: %{String.t() => String.t()}
  def answers(%__MODULE__{reach: reach, carry: carry}),
    do: %{"reach" => Atom.to_string(reach), "carry" => Atom.to_string(carry)}
end
