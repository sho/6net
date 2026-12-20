defmodule SixnetAccounts.Orgs.Policies do
  @moduledoc """
  Reads, validates, updates, and clears an organisation's Tailscale-style
  HuJSON access control policy through the control API.

  Any live member may read or dry-run validate the policy; only an owner may
  save or clear it.
  """

  import Ecto.Query

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Repo

  @read_ms 10_000

  @type error ::
          :not_found
          | :forbidden
          | :org_not_ready
          | :etag_mismatch
          | :invalid_request
          | :not_ready
          | :retry
          | {:invalid_policy, [map()]}

  @doc "Reads the organisation's current access policy."
  @spec get(Account.t(), String.t()) :: {:ok, Org.t(), atom(), map()} | {:error, error()}
  def get(%Account{} = account, slug) when is_binary(slug) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :get,
             path: "/networks/#{org.id}/policy",
             actor: Commands.actor(account)
           }) do
      {:ok, org, role, body}
    end
  end

  @doc "Dry-run validates a HuJSON policy and runs its inline tests without saving."
  @spec validate(Account.t(), String.t(), term()) :: {:ok, Org.t(), map()} | {:error, error()}
  def validate(%Account{} = account, slug, raw_policy)
      when is_binary(slug) and is_binary(raw_policy) do
    with {:ok, org, _role} <- Orgs.for_member(account, slug),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(
             %{
               method: :post,
               path: "/networks/#{org.id}/policy/validate",
               body: %{"policy" => raw_policy},
               actor: Commands.actor(account)
             },
             unkeyed: true
           ) do
      {:ok, org, body}
    end
  end

  def validate(_account, _slug, _other), do: {:error, :invalid_request}

  @doc """
  Replaces the organisation's access policy. Owner-only.

  Options:
    * `:if_match` — optional ETag string for optimistic concurrency.
    * `:idempotency_key` — optional key; defaults to a fresh UUIDv7 key.
  """
  @spec set(Account.t(), String.t(), term(), keyword()) ::
          {:ok, Org.t(), map()} | {:error, error()}
  def set(account, slug, raw_policy, opts \\ [])

  def set(%Account{} = account, slug, raw_policy, opts)
      when is_binary(slug) and is_binary(raw_policy) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- owner(role),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :put,
             path: "/networks/#{org.id}/policy",
             body: %{"policy" => raw_policy},
             key: opts[:idempotency_key] || "pol:#{UUIDv7.generate()}",
             headers: if_match_header(opts[:if_match]),
             actor: Commands.actor(account)
           }) do
      {:ok, org, body}
    end
  end

  def set(_account, _slug, _other, _opts), do: {:error, :invalid_request}

  @doc "Clears the organisation's access policy back to default-deny. Owner-only."
  @spec clear(Account.t(), String.t(), keyword()) :: {:ok, Org.t(), map()} | {:error, error()}
  def clear(%Account{} = account, slug, opts \\ []) when is_binary(slug) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- owner(role),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :delete,
             path: "/networks/#{org.id}/policy",
             key: opts[:idempotency_key] || "pol:#{UUIDv7.generate()}",
             headers: if_match_header(opts[:if_match]),
             actor: Commands.actor(account)
           }) do
      {:ok, org, body}
    end
  end

  @doc "Live members of the organisation with their canonical email handles, for the policy editor reference."
  @spec members(Org.t()) :: [
          %{account_id: Ecto.UUID.t(), label: String.t(), email: String.t() | nil, role: atom()}
        ]
  def members(%Org{id: id}) do
    from(m in Orgs.live(),
      join: a in Account,
      on: a.id == m.account_id,
      where: m.org_id == ^id,
      order_by: [a.label, a.id],
      select: %{account_id: a.id, label: a.label, email: a.email, role: m.role}
    )
    |> Repo.all()
    |> Enum.sort_by(&(&1.role != :owner))
  end

  defp owner(:owner), do: :ok
  defp owner(_role), do: {:error, :forbidden}

  defp ready(%Org{closed_at: closed_at}) when not is_nil(closed_at), do: {:error, :not_found}
  defp ready(%Org{prefix: nil}), do: {:error, :org_not_ready}
  defp ready(%Org{}), do: :ok

  defp if_match_header(nil), do: []
  defp if_match_header(""), do: []
  defp if_match_header(etag) when is_binary(etag), do: [{"if-match", etag}]

  defp call_control(req, opts \\ []) do
    case Client.call(req, Keyword.put_new(opts, :timeout_ms, @read_ms)) do
      {:ok, %Answer{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %Answer{status: 409, body: %{"error" => "etag_mismatch"}}} ->
        {:error, :etag_mismatch}

      {:ok, %Answer{status: 409, body: %{"error" => "no_prefix"}}} ->
        {:error, :org_not_ready}

      {:ok, %Answer{status: 404}} ->
        {:error, :org_not_ready}

      {:ok, %Answer{status: 422, body: %{"error" => "invalid_policy", "diagnostics" => diags}}}
      when is_list(diags) ->
        {:error, {:invalid_policy, diags}}

      {:ok, %Answer{status: 422}} ->
        {:error, :invalid_request}

      {:error, {:paused, _reason}} ->
        {:error, :not_ready}

      _other ->
        {:error, :retry}
    end
  end
end
