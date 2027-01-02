defmodule Sixnet.Overlay.ServiceKinds do
  @moduledoc """
  A tenant's own kinds of service: defining one, reading them, retiring one.

  `Sixnet.Overlay.ServiceKind` says what a definition is. This is what may be
  done with one.

  ## Whether tenants may define kinds at all

  `enabled?/0` is the setting `SERVICE_KINDS`, read once when the system
  starts and off unless it is turned on. While it is off no call defines,
  reads or retires a kind, and a service names only the nine kinds the control
  plane defines. Definitions and the services that copied them outlive the
  setting: a service of a tenant's kind that exists is read as it was written,
  on or off (`Sixnet.Overlay.Kinds`).

  ## Defining

  `define/3` is told a name and the answers. The same name with the same
  answers again is the definition there is. With other answers it is
  `{:error, :kind_defined}`: a definition is never changed, since services
  have copied it. A retired name is `{:error, :kind_retired}` whatever the
  answers, for good.

  A tenant holds at most `limit/0` definitions, retired ones counted, since a
  retired name is kept for good. The count and the insert are made under an
  advisory lock on the tenant, which is the only lock this module takes, so
  two definitions at once cannot both be the last.

  ## Retiring

  `retire/2` stops new services of the kind. It changes no service: one that
  stands keeps the answers it copied, and is still approved, reached and
  removed as before. A retired kind stays in `list/1`, marked.

  ## A name the control plane defines later

  A tenant cannot define one of the nine names (`Sixnet.Overlay.ServiceKind`).
  Were a tenth added to `Sixnet.Overlay.Kinds`' table while some tenant
  already had a kind of that name, the tenant's services under it would be
  read by the table from then on, with answers the tenant never chose. So the
  table takes no new name while tenants can define their own, and a release
  that breaks that rule does not serve: `clashes/0` is asked when the
  migrations have run (`Sixnet.Release.migrate/0`) and when the system starts
  (`Sixnet.Overlay.ServiceKinds.NameCheck`), and either stops on a clash.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.ServiceKind
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  @limit 128

  @reaches %{"open" => :open, "owner" => :owner, "gateway" => :gateway}
  @carries %{"none" => :none, "socket" => :socket}

  @type refusal ::
          :kind_name_invalid
          | :kind_name_reserved
          | :carry_needs_gateway
          | :kind_defined
          | :kind_retired
          | :kind_limit
          | :invalid

  @doc "Whether tenants may define kinds of their own in this deployment."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:sixnet, :service_kinds, false) == true

  @doc "How many definitions a tenant may hold, retired ones counted."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "The tenant's definitions, retired ones included, oldest first."
  @spec list(Tenant.t()) :: [ServiceKind.t()]
  def list(%Tenant{id: tenant_id}) do
    Repo.all(
      from(kind in ServiceKind,
        where: kind.tenant_id == ^tenant_id,
        order_by: [asc: kind.inserted_at, asc: kind.name]
      )
    )
  end

  @doc """
  The tenant's definition of a name, retired or not. Any word that is not the
  form of a name is `{:error, :not_found}` without the table being asked.
  """
  @spec fetch(Tenant.t() | Ecto.UUID.t(), term()) :: {:ok, ServiceKind.t()} | {:error, :not_found}
  def fetch(%Tenant{id: tenant_id}, name), do: fetch(tenant_id, name)

  def fetch(tenant_id, name) when is_binary(tenant_id) do
    with true <- name?(name),
         %ServiceKind{} = kind <- Repo.get_by(ServiceKind, tenant_id: tenant_id, name: name) do
      {:ok, kind}
    else
      _none -> {:error, :not_found}
    end
  end

  @doc """
  Defines a kind: `name`, and `attrs` as the tenant sent them, which are
  `"reach"` (`"open"`, `"owner"` or `"gateway"`), `"carry"` (`"none"`, which it
  is when absent, or `"socket"`; said, it is one of the two and nothing else,
  null included) and `"port"` (the kind's one port; absent or null for none).

  Refused, in this order: a name that is not the form of one
  (`:kind_name_invalid`); one of the nine (`:kind_name_reserved`); an answer
  that is not one of its words, or a port that is not one (`:invalid`);
  `"socket"` without `"gateway"` (`:carry_needs_gateway`); then, under the
  tenant's lock, a name already defined with other answers (`:kind_defined`),
  a retired name (`:kind_retired`) and a tenant that holds `limit/0`
  (`:kind_limit`).
  """
  @spec define(Tenant.t(), term(), map()) :: {:ok, ServiceKind.t()} | {:error, refusal()}
  def define(%Tenant{id: tenant_id}, name, attrs) when is_map(attrs) do
    with :ok <- free_name(name),
         {:ok, answers} <- answers(attrs) do
      Repo.transaction(fn ->
        :ok = lock(tenant_id)

        case Repo.get_by(ServiceKind, tenant_id: tenant_id, name: name) do
          nil -> insert(tenant_id, name, answers)
          %ServiceKind{} = defined -> same(defined, answers)
        end
        |> case do
          {:ok, kind} -> kind
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  def define(%Tenant{}, _name, _not_a_map), do: {:error, :invalid}

  defp free_name(name) do
    cond do
      not name?(name) -> {:error, :kind_name_invalid}
      match?({:ok, _kind}, Kinds.fetch(name)) -> {:error, :kind_name_reserved}
      true -> :ok
    end
  end

  defp answers(attrs) do
    with {:ok, reach} <- word(@reaches, attrs["reach"]),
         {:ok, carry} <- carry(attrs),
         {:ok, port} <- port(attrs["port"]) do
      if carry == :socket and reach != :gateway,
        do: {:error, :carry_needs_gateway},
        else: {:ok, %{reach: reach, carry: carry, port: port}}
    end
  end

  # `none` where it is not said at all. Said, it is one of its two words:
  # null and false are neither.
  defp carry(attrs) do
    case Map.fetch(attrs, "carry") do
      :error -> {:ok, :none}
      {:ok, said} -> word(@carries, said)
    end
  end

  defp word(words, word) when is_binary(word) do
    with :error <- Map.fetch(words, word), do: {:error, :invalid}
  end

  defp word(_words, _not_a_word), do: {:error, :invalid}

  defp port(nil), do: {:ok, nil}
  defp port(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}
  defp port(_not_a_port), do: {:error, :invalid}

  defp same(%ServiceKind{retired_at: at}, _answers) when not is_nil(at),
    do: {:error, :kind_retired}

  defp same(%ServiceKind{} = defined, answers) do
    if Map.take(defined, [:reach, :carry, :port]) == answers,
      do: {:ok, defined},
      else: {:error, :kind_defined}
  end

  defp insert(tenant_id, name, answers) do
    held = Repo.aggregate(from(kind in ServiceKind, where: kind.tenant_id == ^tenant_id), :count)

    if held >= @limit do
      {:error, :kind_limit}
    else
      %ServiceKind{}
      |> ServiceKind.changeset(Map.merge(answers, %{tenant_id: tenant_id, name: name}))
      |> Repo.insert()
      |> case do
        {:ok, kind} -> {:ok, kind}
        # Every rule was asked above; what the changeset still refuses is not
        # the tenant's to mend.
        {:error, %Ecto.Changeset{}} -> {:error, :invalid}
      end
    end
  end

  # Held to the end of the transaction, and the only lock taken in it.
  defp lock(tenant_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
      "service_kinds:" <> tenant_id
    ])

    :ok
  end

  @doc """
  Retires the tenant's kind of this name, for good: it takes no new service
  from now on. Retiring a retired one answers it as it is. No such kind is
  `{:error, :not_found}`.
  """
  @spec retire(Tenant.t(), term()) :: {:ok, ServiceKind.t()} | {:error, :not_found}
  def retire(%Tenant{id: tenant_id} = tenant, name) do
    if name?(name) do
      Repo.update_all(
        from(kind in ServiceKind,
          where: kind.tenant_id == ^tenant_id and kind.name == ^name,
          where: is_nil(kind.retired_at)
        ),
        set: [retired_at: DateTime.utc_now(), updated_at: DateTime.utc_now()]
      )
    end

    fetch(tenant, name)
  end

  @doc """
  The tenant's definition a service names as its kind, while tenants may
  define kinds: `{:ok, definition}`, retired or not, or `:error` for a word
  the tenant has not defined, any word that is not the form of a name, and
  every word while the setting is off.
  """
  @spec for_service(Tenant.t() | Ecto.UUID.t(), term()) :: {:ok, ServiceKind.t()} | :error
  def for_service(tenant, word) do
    with true <- enabled?(),
         {:ok, definition} <- fetch(tenant, word) do
      {:ok, definition}
    else
      _none -> :error
    end
  end

  @doc """
  Every definition whose name is one the control plane defines, as `{tenant
  id, name}`: none, unless a release added a name to
  `Sixnet.Overlay.Kinds`' table that a tenant already had. One statement.

  A database that has no such table yet holds no definition, and that is
  `{:ok, []}`. Where the statement was not answered, `{:error, {why, error}}`:

    * `:unreachable`, the database could not be asked now: there was no
      connection, or the server said it could not answer (it is starting or
      shutting down, has no connection or no room left, or cancelled the
      statement). Asking again later may be answered.
    * `:failed`, the server refused the statement itself, for any other
      reason. Asking again is refused again, so this is never read as a
      database that cannot be reached, and never as no clash.
  """
  @spec clashes(Ecto.Repo.t()) ::
          {:ok, [{Ecto.UUID.t(), String.t()}]}
          | {:error, {:unreachable | :failed, Exception.t()}}
  def clashes(repo \\ Repo) do
    names = Enum.map(Kinds.names(), &Kinds.to_word/1)

    "SELECT tenant_id, name FROM service_kinds WHERE name = ANY($1) ORDER BY name, tenant_id"
    |> repo.query([names])
    |> case do
      {:ok, %{rows: rows}} ->
        {:ok, for([tenant_id, name] <- rows, do: {Ecto.UUID.cast!(tenant_id), name})}

      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
        {:ok, []}

      {:error, error} ->
        {:error, {unanswered(error), error}}
    end
  rescue
    # No connection to ask on.
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError] ->
      {:error, {:unreachable, error}}
  end

  # The classes of SQLSTATE in which the server says it cannot answer now:
  # connection exception, insufficient resources, operator intervention.
  @cannot_now ~w(08 53 57)

  defp unanswered(%DBConnection.ConnectionError{}), do: :unreachable

  defp unanswered(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2), _rest::binary>>}})
       when class in @cannot_now,
       do: :unreachable

  defp unanswered(_refused), do: :failed

  @doc """
  Raises where `clashes/1` finds any, naming each tenant and word, and where
  it was not answered, with the error. `:ok` otherwise.
  """
  @spec refuse_clashes!(Ecto.Repo.t()) :: :ok
  def refuse_clashes!(repo \\ Repo) do
    case clashes(repo) do
      {:ok, []} ->
        :ok

      {:ok, clashes} ->
        raise "this release does not serve this database: " <>
                Enum.map_join(clashes, "; ", &describe/1)

      # What passes, which the command that migrates has a status for.
      {:error, {_why, %Postgrex.Error{postgres: %{code: code}} = error}}
      when code in [:lock_not_available, :deadlock_detected] ->
        raise error

      {:error, {_why, error}} ->
        raise "the database could not be asked whether a tenant's kind of service bears a " <>
                "name the control plane defines: " <> said(error)
    end
  end

  @doc "An error `clashes/1` was answered with, as one line."
  @spec said(Exception.t()) :: String.t()
  def said(error), do: error |> Exception.message() |> String.replace(~r/\s+/, " ")

  @doc "What `clashes/1` found, as a line for each: the tenant and the word."
  @spec describe({Ecto.UUID.t(), String.t()}) :: String.t()
  def describe({tenant_id, name}) do
    "tenant #{tenant_id} has defined a kind of service named #{inspect(name)}, " <>
      "which is now a name the control plane defines"
  end

  defp name?(name), do: is_binary(name) and Regex.match?(ServiceKind.name_form(), name)
end
