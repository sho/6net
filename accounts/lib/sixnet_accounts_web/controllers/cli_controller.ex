defmodule SixnetAccountsWeb.CliController do
  @moduledoc """
  `/cli/v1`: what a CLI token can do.

  It cannot change sign-in methods, create organisations, invite, remove
  members or touch another device: those need the web. So a token stolen
  after its device joined can misuse only that device.

  Every answer is JSON. Errors are `{"error": "<name>"}`. Nothing here logs a
  body, and join material passes through without being kept.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.Arrivals
  alias SixnetAccounts.Cli.Devices
  alias SixnetAccounts.Cli.Enrolling
  alias SixnetAccounts.Cli.Shares
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites
  alias SixnetAccounts.Orgs.Policies
  alias SixnetAccountsWeb.ClientAddress

  @doc "The account, this token, and the account's organisations, with whether each is in force."
  def me(conn, _params) do
    %{account: account, cli_token: token} = conn.assigns

    json(conn, %{
      account: %{id: account.id, email: account.email, label: account.label},
      token: %{id: token.id, device_label: token.device_label, node_id: token.node_id},
      orgs:
        for {org, role} <- Orgs.list(account) do
          status = Orgs.network_status(org)

          %{
            id: org.id,
            slug: org.slug,
            name: org.name,
            personal: org.personal,
            role: role,
            prefix: org.prefix,
            status: status,
            in_force: status == :in_force
          }
        end
    })
  end

  @doc "Enrols this device: `{label}`, with the CLI's `Idempotency-Key`."
  def enrol(conn, params) do
    %{account: account, cli_token: token} = conn.assigns
    key = conn |> get_req_header("idempotency-key") |> List.first()

    case Enrolling.enrol(account, token, params["label"], key) do
      {:ok, answer} -> conn |> put_status(201) |> json(answer)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Binds this token to the device it enrolled: `{node_id}`."
  def bind(conn, params) do
    %{account: account, cli_token: token} = conn.assigns

    case Devices.bind(account, token, params["node_id"]) do
      {:ok, _bound} -> json(conn, %{node_id: Ecto.UUID.cast!(params["node_id"])})
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "The account's devices, each with its address in each organisation."
  def devices(conn, _params) do
    %{account: account, cli_token: token} = conn.assigns

    json(conn, %{
      devices:
        for device <- Devices.list(account) do
          %{
            node_id: device.node_id,
            name: device.name,
            this_device: device.node_id == token.node_id,
            first_seen_at: device.first_seen_at,
            sign_in_expires_at: device.sign_in_expires_at,
            expired: device.expired,
            removing: device.removing,
            needs_attention: device.needs_attention,
            shares: device.shares,
            addresses:
              for address <- device.addresses do
                %{
                  org_id: address.org_id,
                  slug: address.slug,
                  name: address.name,
                  address: address.address
                }
              end
          }
          |> then(
            &if(device.last_seen_at,
              do: Map.put(&1, :last_seen_at, device.last_seen_at),
              else: &1
            )
          )
        end
    })
  end

  @doc """
  Removes this device from every network of the account's, and ends this
  token. A machine another service has too stays on 6net for that service.
  """
  def remove(conn, _params) do
    %{account: account, cli_token: token} = conn.assigns

    case Devices.remove_own(account, token) do
      {:ok, nil} ->
        json(conn, %{removed: nil, in_force: true})

      {:ok, lane} ->
        in_force = Control.deliver([lane]) == :in_force
        json(conn, %{removed: token.node_id, in_force: in_force})

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  @doc """
  Shares a port of this device in one organisation, with this person's other
  devices there: `{org, port, kind}`. `api` also lets 6net's gateway in;
  `ssh` and `desk` do not.
  """
  def share(conn, params) do
    %{account: account, cli_token: token} = conn.assigns

    with {:ok, org, share, command} <- Shares.share(account, token, params),
         {:ok, in_force} <- delivered(org, command) do
      json(conn, %{
        org: org_view(org),
        node_id: share.node_id,
        port: share.port,
        kind: share.kind,
        gateway_access: Shares.gateway_access?(share.kind),
        in_force: in_force
      })
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc """
  Stops sharing a port of this device in one organisation: `{org, port}`, in
  the body or the query. Stopping what is not shared is not an error.
  """
  def unshare(conn, params) do
    %{account: account, cli_token: token} = conn.assigns

    with {:ok, org, command} <- Shares.unshare(account, token, params),
         {:ok, in_force} <- delivered(org, command) do
      json(conn, %{
        org: org_view(org),
        node_id: token.node_id,
        port: params["port"] |> to_string() |> String.to_integer(),
        in_force: in_force
      })
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  # Gives the organisation's lane its few seconds, then says how the command
  # stands. One the control API refused is the person's to hear about.
  defp delivered(_org, nil), do: {:ok, true}

  defp delivered(org, command) do
    _delivered = Control.deliver([org.id])

    case Shares.outcome(command) do
      :in_force -> {:ok, true}
      :taking_effect -> {:ok, false}
      {:refused, reason} -> {:error, reason}
    end
  end

  defp org_view(org), do: %{id: org.id, slug: org.slug, name: org.name}

  @doc """
  Accepts an invitation link: `{token}`. With `with_devices: true` the answer to
  a join tells the person how each of their devices stands in the organisation
  (`SixnetAccounts.Cli.Arrivals`), if it could be read which they are.
  """
  def accept_invite(conn, params) do
    account = conn.assigns.account

    case Invites.accept(account, params["token"], ClientAddress.caller(conn)) do
      {:ok, result, org} ->
        in_force = result == :already_member or Control.deliver([org.id]) == :in_force

        answer = %{
          result: result,
          in_force: in_force,
          org: %{id: org.id, slug: org.slug, name: org.name}
        }

        if result == :joined and params["with_devices"] == true,
          do: json(conn, Map.merge(answer, arrivals(conn, org, in_force))),
          else: json(conn, answer)

      {:error, {:rate_limited, seconds}} ->
        conn |> put_resp_header("retry-after", to_string(seconds)) |> error(429, "rate_limited")

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  defp arrivals(conn, org, in_force) do
    %{account: account, cli_token: token} = conn.assigns

    case Arrivals.read(account, org, in_force) do
      :unknown ->
        %{}

      devices ->
        %{devices: Enum.map(devices, &Map.put(&1, :this_device, &1.node_id == token.node_id))}
    end
  end

  @doc "Ends this token. Devices stay connected."
  def end_token(conn, _params) do
    %{account: account, cli_token: token} = conn.assigns
    _ended = Tokens.revoke(account, token.id)
    send_resp(conn, 204, "")
  end

  @doc "Reads an organisation's JSON access policy. Any member may read."
  def show_policy(conn, %{"slug" => slug}) do
    case Policies.get(conn.assigns.account, slug) do
      {:ok, org, _role, policy} ->
        json(conn, Map.put(policy, "org", org_view(org)))

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  @doc "Dry-run validates a HuJSON access policy without saving."
  def validate_policy(conn, %{"slug" => slug} = params) do
    case Policies.validate(conn.assigns.account, slug, params["policy"]) do
      {:ok, _org, result} -> json(conn, result)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Replaces an organisation's JSON access policy. Owner-only."
  def put_policy(conn, %{"slug" => slug} = params) do
    opts = [
      if_match: conn |> get_req_header("if-match") |> List.first(),
      idempotency_key: conn |> get_req_header("idempotency-key") |> List.first()
    ]

    case Policies.set(conn.assigns.account, slug, params["policy"], opts) do
      {:ok, org, saved} -> json(conn, Map.put(saved, "org", org_view(org)))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Clears an organisation's JSON access policy. Owner-only."
  def delete_policy(conn, %{"slug" => slug}) do
    opts = [
      if_match: conn |> get_req_header("if-match") |> List.first(),
      idempotency_key: conn |> get_req_header("idempotency-key") |> List.first()
    ]

    case Policies.clear(conn.assigns.account, slug, opts) do
      {:ok, org, cleared} -> json(conn, Map.put(cleared, "org", org_view(org)))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Sets org-scoped tags (`tag:*`) on a node in an organisation. Owner-only."
  def set_node_tags(conn, %{"slug" => slug, "node_id" => node_id} = params) do
    opts = [idempotency_key: conn |> get_req_header("idempotency-key") |> List.first()]

    case Policies.set_node_tags(conn.assigns.account, slug, node_id, params["tags"], opts) do
      {:ok, org, updated} -> json(conn, Map.put(updated, "org", org_view(org)))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Lists open cross-organisation links. Any member may read."
  def list_links(conn, %{"slug" => slug}) do
    case Policies.list_links(conn.assigns.account, slug) do
      {:ok, org, links} -> json(conn, Map.put(links, "org", org_view(org)))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Offers a cross-organisation link to `consumer_slug`. Owner-only."
  def offer_link(conn, %{"slug" => slug} = params) do
    opts = [idempotency_key: conn |> get_req_header("idempotency-key") |> List.first()]

    case Policies.offer_link(conn.assigns.account, slug, params["consumer_slug"], opts) do
      {:ok, _org, offered} -> conn |> put_status(201) |> json(offered)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Accepts a pending cross-organisation link offer using its one-time token. Owner-only."
  def accept_link(conn, %{"slug" => slug} = params) do
    opts = [idempotency_key: conn |> get_req_header("idempotency-key") |> List.first()]

    case Policies.accept_link(conn.assigns.account, slug, params["token"], opts) do
      {:ok, _org, accepted} -> json(conn, accepted)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Revokes an open cross-organisation link from either side. Owner-only."
  def revoke_link(conn, %{"slug" => slug, "link_id" => link_id}) do
    opts = [idempotency_key: conn |> get_req_header("idempotency-key") |> List.first()]

    case Policies.revoke_link(conn.assigns.account, slug, link_id, opts) do
      {:ok, _org, revoked} -> json(conn, revoked)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp refuse(conn, {:invalid_policy, diagnostics}) do
    conn
    |> put_status(422)
    |> json(%{error: "invalid_policy", diagnostics: diagnostics})
  end

  defp refuse(conn, {:held, until}) do
    seconds = max(DateTime.diff(until, DateTime.utc_now()), 1)

    conn
    |> put_resp_header("retry-after", to_string(seconds))
    |> put_status(409)
    |> json(%{error: "enrolment_held", until: until})
  end

  defp refuse(conn, reason) when reason in [:token_ended, :account_closed],
    do: error(conn, 401, "unauthorized")

  defp refuse(conn, :not_ready),
    do: conn |> put_resp_header("retry-after", "5") |> error(503, "not_ready")

  # `:not_listed_yet` is a binding asked for before the personal network has
  # the device the account was just given (`SixnetAccounts.Cli.Devices.bind/3`).
  defp refuse(conn, reason) when reason in [:retry, :unknown, :not_listed_yet],
    do: conn |> put_resp_header("retry-after", "2") |> error(503, "retry")

  defp refuse(conn, :no_networks_left_today),
    do: conn |> put_resp_header("retry-after", "3600") |> error(503, "no_networks_left_today")

  defp refuse(conn, :too_many_enrolments),
    do: conn |> put_resp_header("retry-after", "3600") |> error(429, "too_many_enrolments")

  defp refuse(conn, reason) do
    {status, name} = status(reason)
    error(conn, status, name)
  end

  defp status(:invalid_idempotency_key), do: {400, "invalid_idempotency_key"}
  defp status(:invalid_request), do: {400, "invalid_request"}
  defp status(:not_joined), do: {409, "not_joined"}
  defp status(:org_not_ready), do: {409, "org_not_ready"}
  defp status(:device_not_in_org), do: {409, "device_not_in_org"}
  defp status(:port_taken), do: {409, "port_taken"}
  defp status(:kind_not_allowed), do: {422, "kind_not_allowed"}
  defp status(:invalid_label), do: {422, "invalid_label"}
  defp status(:invalid_node), do: {422, "invalid_node"}
  defp status(:already_joined), do: {409, "already_joined"}
  defp status(:too_many_devices), do: {409, "too_many_devices"}
  defp status(:not_enrolled), do: {409, "not_enrolled"}
  defp status(:too_early), do: {409, "not_this_enrolment"}
  defp status(:bound_elsewhere), do: {409, "bound_elsewhere"}
  defp status(:not_found), do: {404, "not_found"}
  defp status(:invalid_invite), do: {404, "invalid_invite"}
  defp status(:invite_used), do: {410, "invite_used"}
  defp status(:invite_expired), do: {410, "invite_expired"}
  defp status(:wrong_account), do: {403, "wrong_account"}
  defp status(:forbidden), do: {403, "forbidden"}
  defp status(:tag_not_allowed), do: {403, "tag_not_allowed"}
  defp status(:etag_mismatch), do: {409, "etag_mismatch"}
  defp status(:already_linked), do: {409, "already_linked"}
  defp status(:invalid_tag), do: {422, "invalid_tag"}
  defp status(:self_link), do: {422, "self_link"}
  defp status(:org_closed), do: {410, "org_closed"}
  defp status(:org_full), do: {409, "org_full"}
  defp status(other), do: {422, to_string(other)}

  defp error(conn, status, name), do: conn |> put_status(status) |> json(%{error: name})
end
