defmodule SixnetAccountsWeb.NodeWithdrawalController do
  @moduledoc """
  `POST /overlay/self/revoke`: a device leaving 6net, passed on to the control
  plane.

  A device withdraws itself at the address it holds as its origin, with its
  node id and its node credential (`6net leave`). One that joined with
  `6net login` holds this service's address, because that is where its tenant's
  people sign in. So the request arrives here, and here it is handed to the
  control plane's own route of the same name, and the answer handed back with
  its status and body as they came.

  Nobody is signed in and no account is looked up. This service cannot check a
  node credential: only the control plane has what it is checked against. So
  it does not decide whose the node is, and must not be made to. Passing the
  request on gives a caller nothing they would not have by sending it to the
  control plane themselves, whichever tenant the node belongs to, and a check
  of ownership made here would be a check of a node id, which is no secret.

  What this service knows of the device comes right as it does after any
  other change: the control API's events say the node's network changed, and
  the node is no longer in it (`SixnetAccounts.Control.Events`).

  The credential is never kept. It is not logged: the route logs nothing, the
  parameter is filtered, and a failure is logged by its name alone
  (`SixnetAccounts.Control.Client.withdraw_node/2`).

  ## What is answered

  - What the control plane answered, its status and body unchanged, when it
    answered in JSON: `200 {"status":"revoked"}`, also for a node that was
    revoked already; `401 unauthorized`; `429 rate_limited`; `503
    revocation_unavailable`. It is always sent on as JSON.
  - `401 unauthorized`, without asking, for a body that is not a node id and a
    credential of a length either can have: what the control plane says of
    one.
  - `429 rate_limited` with `Retry-After`, without asking, to a caller who has
    asked ten times in ten minutes. It is a count of every request, since
    nothing here can tell a right credential from a wrong one. So anybody who
    shares a caller's address, behind the same NAT or in the same IPv6 `/64`,
    can use the count up with one request a minute, and a device there is
    then told 429 until they stop: it removes nothing and can be run again.
    The control plane counts only those whose credential failed, thirty a
    minute for the address they come from, which for all of these is this
    service's; a node with its credential is not counted there.
  - `503 revocation_unavailable` when the control plane did not answer, or
    answered with a redirect, with something that is not JSON, or at more
    length than any answer of its has. `6net leave` then removes nothing and
    can be run again.
  - `503 revocation_unavailable` with `Retry-After`, and nothing sent, while
    the service is paused, for whatever reason. What is at the control
    plane's address is then not known to be the control plane, and is not
    given a node's credential. The device leaves when the service has been
    resumed.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.RateLimit
  alias SixnetAccountsWeb.ClientAddress

  # A node id is a UUID, and a credential 43 characters.
  @node_id_bytes 64
  @credential_bytes 512

  # A pause lasts until somebody has looked: no sooner than this.
  @paused_retry_seconds "300"

  def revoke(conn, _params) do
    with {:ok, node_id, credential} <- asked(conn.body_params),
         :ok <- RateLimit.hit(:node_withdrawal_by_caller, ClientAddress.caller(conn)),
         {:ok, {status, body}} <- Client.withdraw_node(node_id, credential) do
      # Always as JSON, and never as whatever it might be taken for: this is
      # the address people sign in at.
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_resp(status, body)
    else
      :malformed ->
        error(conn, 401, "unauthorized")

      {:error, {:rate_limited, seconds}} ->
        conn |> put_resp_header("retry-after", to_string(seconds)) |> error(429, "rate_limited")

      {:error, :no_answer} ->
        error(conn, 503, "revocation_unavailable")

      {:error, :paused} ->
        conn
        |> put_resp_header("retry-after", @paused_retry_seconds)
        |> error(503, "revocation_unavailable")
    end
  end

  defp asked(%{"node_id" => node_id, "credential" => credential})
       when is_binary(node_id) and is_binary(credential) and
              byte_size(node_id) in 1..@node_id_bytes//1 and
              byte_size(credential) in 1..@credential_bytes//1,
       do: {:ok, node_id, credential}

  defp asked(_other), do: :malformed

  defp error(conn, status, name), do: conn |> put_status(status) |> json(%{error: name})
end
