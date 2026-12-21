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
          | :invalid_tag
          | :tag_not_allowed
          | :self_link
          | :already_linked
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

  @doc "Reads per-node org-scoped tags from the control API's node listing. Any member may read."
  @spec node_tags(Account.t(), String.t()) ::
          {:ok, %{String.t() => [String.t()]}} | {:error, error()}
  def node_tags(%Account{} = account, slug) when is_binary(slug) do
    with {:ok, org, _role} <- Orgs.for_member(account, slug),
         :ok <- ready(org),
         {:ok, %{"nodes" => nodes}} when is_list(nodes) <-
           call_control(%{
             method: :get,
             path: "/networks/#{org.id}/nodes",
             actor: Commands.actor(account)
           }) do
      tags_by_node =
        for %{"node_id" => node_id} = node <- nodes, is_binary(node_id), into: %{} do
          tags =
            case node["tags"] do
              list when is_list(list) -> Enum.filter(list, &is_binary/1)
              _other -> []
            end

          {node_id, tags}
        end

      {:ok, tags_by_node}
    else
      {:ok, _unexpected} -> {:error, :retry}
      error -> error
    end
  end

  @doc "Sets org-scoped tags (`tag:*`) on one node in the organisation. Owner-only."
  @spec set_node_tags(Account.t(), String.t(), String.t(), term(), keyword()) ::
          {:ok, Org.t(), map()} | {:error, error()}
  def set_node_tags(account, slug, node_id, tags, opts \\ [])

  def set_node_tags(%Account{} = account, slug, node_id, tags, opts)
      when is_binary(slug) and is_binary(node_id) and is_list(tags) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- owner(role),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :put,
             path: "/networks/#{org.id}/nodes/#{URI.encode_www_form(node_id)}/tags",
             body: %{"tags" => tags},
             key: opts[:idempotency_key] || "tag:#{UUIDv7.generate()}",
             actor: Commands.actor(account)
           }) do
      {:ok, org, body}
    end
  end

  def set_node_tags(_account, _slug, _node_id, _tags, _opts), do: {:error, :invalid_request}

  @doc "Lists open outgoing and incoming cross-organisation links. Any member may read."
  @spec list_links(Account.t(), String.t()) :: {:ok, Org.t(), map()} | {:error, error()}
  def list_links(%Account{} = account, slug) when is_binary(slug) do
    with {:ok, org, _role} <- Orgs.for_member(account, slug),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :get,
             path: "/networks/#{org.id}/links",
             actor: Commands.actor(account)
           }) do
      {:ok, org, body}
    end
  end

  @doc "Offers a bilateral cross-org link to `consumer_slug`. Owner-only."
  @spec offer_link(Account.t(), String.t(), term(), keyword()) ::
          {:ok, Org.t(), map()} | {:error, error()}
  def offer_link(account, slug, consumer_slug, opts \\ [])

  def offer_link(%Account{} = account, slug, consumer_slug, opts)
      when is_binary(slug) and is_binary(consumer_slug) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- owner(role),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :post,
             path: "/networks/#{org.id}/links",
             body: %{"consumer_slug" => String.trim(consumer_slug)},
             key: opts[:idempotency_key] || "lnk:#{UUIDv7.generate()}",
             actor: Commands.actor(account)
           }) do
      {:ok, org, body}
    end
  end

  def offer_link(_account, _slug, _other, _opts), do: {:error, :invalid_request}

  @doc "Accepts a pending cross-org link offer with its one-time token. Owner-only."
  @spec accept_link(Account.t(), String.t(), term(), keyword()) ::
          {:ok, Org.t(), map()} | {:error, error()}
  def accept_link(account, slug, token, opts \\ [])

  def accept_link(%Account{} = account, slug, token, opts)
      when is_binary(slug) and is_binary(token) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- owner(role),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :post,
             path: "/networks/#{org.id}/links/accept",
             body: %{"token" => String.trim(token)},
             key: opts[:idempotency_key] || "lnk:#{UUIDv7.generate()}",
             actor: Commands.actor(account)
           }) do
      {:ok, org, body}
    end
  end

  def accept_link(_account, _slug, _other, _opts), do: {:error, :invalid_request}

  @doc "Revokes an open cross-org link from either side. Owner-only."
  @spec revoke_link(Account.t(), String.t(), String.t(), keyword()) ::
          {:ok, Org.t(), map()} | {:error, error()}
  def revoke_link(%Account{} = account, slug, link_id, opts \\ [])
      when is_binary(slug) and is_binary(link_id) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- owner(role),
         :ok <- ready(org),
         {:ok, body} <-
           call_control(%{
             method: :delete,
             path: "/networks/#{org.id}/links/#{URI.encode_www_form(link_id)}",
             key: opts[:idempotency_key] || "lnk:#{UUIDv7.generate()}",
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
      {:ok, %Answer{status: status, body: %{} = body}} when status in [200, 201] ->
        {:ok, body}

      {:ok, %Answer{status: 403, body: %{"error" => "tag_not_allowed"}}} ->
        {:error, :tag_not_allowed}

      {:ok, %Answer{status: 409, body: %{"error" => "etag_mismatch"}}} ->
        {:error, :etag_mismatch}

      {:ok, %Answer{status: 409, body: %{"error" => "already_linked"}}} ->
        {:error, :already_linked}

      {:ok, %Answer{status: 409, body: %{"error" => "no_prefix"}}} ->
        {:error, :org_not_ready}

      {:ok, %Answer{status: 404}} ->
        {:error, :not_found}

      {:ok, %Answer{status: 422, body: %{"error" => "invalid_tag"}}} ->
        {:error, :invalid_tag}

      {:ok, %Answer{status: 422, body: %{"error" => "self_link"}}} ->
        {:error, :self_link}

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
