defmodule Sixnet.Overlay.Head.Client do
  @moduledoc """
  Sixnet → head (master §2.3's last row, design §4 channel 2): the things a
  World cannot express.

  Everything a node SEES is a World, rendered by `Sixnet.Overlay.Render` and
  pulled by the head. This is the other direction and the small half of it —
  the three writes that have to happen on the head itself because they are
  about the head's own store rather than about what a node is told:

    * `create_preauth_key/1` — `POST /api/v1/preauthkey`, `reusable: false`,
      expiring in ten minutes, `ephemeral` as the caller says;
    * `delete_preauth_key/1` — `DELETE /api/v1/preauthkey?id=…`;
    * `delete_node/1` — `DELETE /api/v1/node/{nodeId}`. A revocation reaches
      the head as a delete, not as a render: a revoked node has no World.

  And two reads, over the same bearer and the same gateway as the three above:

    * `ping/0` — `GET /api/v1/health` — a liveness probe that also proves the
      credential;
    * `node/1` — `GET /api/v1/node/{nodeId}` — whether the head still holds a
      node, which is what makes `delete_node/1` observable from outside.

  All five are grpc-gateway routes on the fork's `/api/v1` surface, generated
  from `proto/headscale/v1/*.proto`; the shapes here were read off
  `gen/openapiv2/headscale/v1/headscale.swagger.json` and are quoted in the
  tests. Every one carries the head's API key as a bearer.

  ## The head has one user, and it is not a tenant

  `user` on a pre-auth key is a **single installation-wide headscale user**,
  configured as `OVERLAY_HEAD_USER_ID`. It is not per organization and must not
  become per organization.

  The fork's `CreatePreAuthKey` makes the field optional on the wire, but its
  database layer still refuses a key that is neither tagged nor owned
  (`hscontrol/db/preauth_keys.go`: `ErrPreAuthKeyNotTaggedOrOwned`), so
  *something* has to be named — and one user is the smallest thing that
  satisfies it. Nothing downstream reads it: in registry mode the fork rewrites
  every outbound netmap from the World this app composes
  (`hscontrol/mapper/registry_rewrite.go`), which is authoritative for
  topology, addressing, naming, DNS and filters. A headscale user contributes
  to none of them.

  So a per-org user would be a second copy of the tenant model, living in the
  one place this design says holds no truth Sixnet cannot regenerate. The
  organization a node belongs to is a `node_grants` row here and a `names`
  entry in its World; it is not a row on the head.

  ## Idempotency

  `delete_preauth_key/1` and `delete_node/1` are idempotent because delete is,
  and because a 404 answers `:ok`: a key or a node the head has already
  forgotten is the state the caller was asking for. `ping/0` writes nothing.

  `create_preauth_key/1` is **not** idempotent and cannot be made so — the
  head mints a fresh key on every call and offers no key by which to ask for
  the same one twice. Sixnet owns that idempotency instead, in the
  enrollment's own states: the enrollment is appended `minting` first, the key
  is created, and `issued` records the key id by guarded append. A crash
  between the two leaves a `minting` enrollment for S3's sweeper and an unused
  key that the expiry alone kills — a short TTL is the whole of what ends an
  unused key. `ephemeral` decides something else entirely: whether the head
  forgets the NODE that used the key.

  ## Why the token is a policy and not a credential

  The head's API key is pinned to the configured base URL as a
  `Sixnet.Net.Policy` rather than a `Sixnet.Net.Credential`, exactly as
  `Sixnet.Sprites.Client` pins its deployment token and for the same one
  reason: `Sixnet.Net.Destination` refuses anything but https, and this base
  is our own — a docker service name on the kamal network in production, a
  loopback port per worktree in development, both plain http. Against a
  provider's host that rule is the point; against our own configured base it
  would forbid the only deployment there is. The policy pin is stricter in
  every other respect — it binds scheme, host, port AND path prefix, not just
  the host — so the key can only ever reach the base this deployment
  configured.

  ## Every call is bounded, and the bound is the caller's

  All five take a `:receive_timeout` (30 seconds by default), because two of
  them are called with the head's own registration transaction open behind
  them and one is a liveness probe — a call that hangs on a head that stopped
  answering mid-response would hold that transaction, and Req's default is to
  wait indefinitely. `retry: false` for the same reason: a caller that wants a
  second attempt is better placed to decide than a retry loop inside a request
  nobody is watching.
  """

  alias Sixnet.Net

  # Master §2.3 pins ten minutes. It is the window a stolen key is worth
  # stealing for: long enough for a machine to finish joining, short enough
  # that a key which leaked out of a transcript or a terminal is dead by the
  # time anybody reads it.
  @preauth_key_ttl_seconds 600

  # How long a call waits for the head to answer. `Sixnet.Sprites.Client`
  # takes the same bound for the same reason: our own service on our own
  # network, and an unbounded wait is a held transaction.
  @receive_timeout_ms 30_000

  @typedoc """
  What the head answers when it has minted a key.

  `expiration` is the head's own answer about when the key dies, parsed from
  the response when it carries one and `nil` when it does not. The caller
  records the EARLIER of that and the instant it asked for, because the head
  is the thing that will actually stop honouring the key.
  """
  @type preauth_key :: %{id: String.t(), key: String.t(), expiration: DateTime.t() | nil}

  @typedoc """
  A refusal. `{:head, status, body}` is an answer we did not want — the head
  said something, and what it said is the evidence. `:head_unreachable` is no
  answer at all: a refused connection, a timeout, a TLS failure, or the net
  door declining a base URL its own pin does not cover.

  The one refusal that does **not** carry the body is a 2xx this module could
  not read: `{:head, status, {:unexpected_body, keys}}`. A success carrying a
  shape we do not recognise is still a success that minted a key, so the body
  holds one — and the caller's first move is to log the refusal. Only the key
  NAMES travel, one level deep, which is enough to say what the head answered
  with and cannot be enough to say what it put inside.
  """
  @type refusal ::
          {:head, non_neg_integer(), term() | {:unexpected_body, [String.t()]}}
          | :head_unreachable

  @doc """
  Mints one non-reusable pre-auth key for one machine to join with.

  `:ephemeral` is **required** and says which kind of node the key is being
  minted for. It does not shorten the KEY's own life — the expiry below is the
  whole of that. It marks every NODE that registers with the key as ephemeral,
  and the head's garbage collector then DELETES such a node once it has stayed
  offline longer than `node.ephemeral.inactivity_timeout`. `true` for a case
  runtime, whose node the head is meant to forget when the case ends; `false`
  for a machine or a user, which keeps its identity across an outage of any
  length. There is no default, deliberately: a silent `true` is how a gateway
  that had merely been offline for half an hour came to be deleted.

  `:expires_at` names the instant the key dies and `:ttl_seconds` says the same
  thing as a duration; a caller holding an instant passes it rather than a
  window it would have to recompute, so the expiry it writes down and the
  expiry it asked for are one value. `:receive_timeout` bounds the wait.
  Nothing else about the key is negotiable: `reusable: false` is what makes one
  key admit one machine.

  Not idempotent — see the moduledoc. The caller must have recorded its
  intention to mint before it calls.
  """
  @spec create_preauth_key(keyword()) :: {:ok, preauth_key()} | {:error, refusal()}
  def create_preauth_key(opts \\ []) do
    body = %{
      user: config!(:user_id),
      reusable: false,
      ephemeral: Keyword.fetch!(opts, :ephemeral),
      expiration: opts |> expires_at() |> DateTime.to_iso8601()
    }

    case issue(opts, method: :post, url: "/api/v1/preauthkey", json: body) do
      {:ok,
       %Req.Response{
         status: status,
         body: %{"preAuthKey" => %{"id" => id, "key" => key} = minted}
       }}
      when status in 200..299 ->
        {:ok, %{id: id, key: key, expiration: expiration(minted)}}

      # A 2xx we could not read. It is still a refusal — a success that did not
      # hand us a key is not one — but the body may hold the key it minted, so
      # only the shape travels. See the `refusal` typedoc.
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:error, {:head, status, {:unexpected_body, keys(body)}}}

      other ->
        refusal(other)
    end
  end

  # An instant if the caller has one, otherwise the window turned into one. The
  # caller's own `expires_at` wins so that what it records and what the head is
  # told are the same value rather than two clock reads a network call apart.
  defp expires_at(opts) do
    case Keyword.fetch(opts, :expires_at) do
      {:ok, %DateTime{} = at} ->
        at

      :error ->
        DateTime.add(
          DateTime.utc_now(),
          Keyword.get(opts, :ttl_seconds, @preauth_key_ttl_seconds),
          :second
        )
    end
  end

  # The head's own answer about when the key dies, where it gave one. A field
  # we cannot parse is the same as a field that is not there: the caller has
  # its own expiry and prefers the earlier of the two, so an unreadable one
  # simply does not get a vote.
  defp expiration(%{"expiration" => value}) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      {:error, _reason} -> nil
    end
  end

  defp expiration(_minted), do: nil

  # Key names, one level deep, and never a value. The envelope alone
  # ("preAuthKey") does not say which field went missing, and the field names
  # under it do — while a value under one of them is the key itself.
  defp keys(body) when is_map(body) do
    body
    |> Enum.flat_map(fn
      {key, value} when is_map(value) -> Enum.map(Map.keys(value), &"#{key}.#{&1}")
      {key, _value} -> [key]
    end)
    |> Enum.sort()
  end

  defp keys(_body), do: []

  @doc """
  Withdraws a pre-auth key the head minted, by the id it answered with.

  The id is a query parameter and not a path segment — the fork's
  `DeletePreAuthKeyRequest` carries `id` alone and grpc-gateway binds it to the
  query string.
  """
  @spec delete_preauth_key(String.t(), keyword()) :: :ok | {:error, refusal()}
  def delete_preauth_key(id, opts \\ []) when is_binary(id) do
    opts |> issue(method: :delete, url: "/api/v1/preauthkey", params: [id: id]) |> deleted()
  end

  @doc """
  Removes a node from the head, by the head's own node id.

  This is how a revocation reaches the head. A revoked node is not rendered a
  World saying it has nothing — it has no World at all — so the head is told to
  forget it.
  """
  @spec delete_node(String.t(), keyword()) :: :ok | {:error, refusal()}
  def delete_node(head_node_id, opts \\ []) when is_binary(head_node_id) do
    settings = config()

    with {:ok, _base_url} <- Keyword.fetch(settings, :base_url),
         {:ok, _api_key} <- Keyword.fetch(settings, :api_key) do
      opts |> issue([method: :delete, url: "/api/v1/node/#{head_node_id}"], settings) |> deleted()
    else
      :error -> {:error, :head_not_configured}
    end
  end

  @doc """
  Does the head still hold this node?

  `{:ok, :present}` or `{:ok, :absent}`, and every other answer is a refusal —
  the same shape as the writes, and for the same reason: a head that could not
  be asked has said nothing about the node, which is not the same as saying it
  has forgotten it. That distinction is the whole value of this reader. It is
  what lets a revocation be observed from outside rather than assumed:
  `delete_node/1` is best-effort and out of band
  (`Sixnet.Overlay.Revocation`), so the live-fire scenario polls this until
  the head agrees the node is gone.

  A 404 is `:absent` for the same reason it is `:ok` on a delete: a node the
  head has already forgotten is a node the head does not hold.
  """
  @spec node(String.t(), keyword()) :: {:ok, :present | :absent} | {:error, refusal()}
  def node(head_node_id, opts \\ []) when is_binary(head_node_id) do
    case issue(opts, method: :get, url: "/api/v1/node/#{head_node_id}") do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> {:ok, :present}
      {:ok, %Req.Response{status: 404}} -> {:ok, :absent}
      other -> refusal(other)
    end
  end

  @doc """
  Asks the head whether it is up, over the same bearer and gateway as the
  writes.

  The fork answers 200 only when its own database ping succeeded — a failed
  ping is an error out of the handler, which grpc-gateway turns into a 5xx — so
  a `:ok` here is a head that can actually serve, not a socket that accepted.
  """
  @spec ping(keyword()) :: :ok | {:error, refusal()}
  def ping(opts \\ []) do
    case issue(opts, method: :get, url: "/api/v1/health") do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> :ok
      other -> refusal(other)
    end
  end

  # A resource the head no longer has is the state the caller asked for, so a
  # 404 is `:ok` rather than something every caller has to special-case.
  defp deleted({:ok, %Req.Response{status: status}}) when status in 200..299, do: :ok
  defp deleted({:ok, %Req.Response{status: 404}}), do: :ok
  defp deleted(other), do: refusal(other)

  defp refusal({:ok, %Req.Response{status: status, body: body}}),
    do: {:error, {:head, status, body}}

  defp refusal({:error, _exception}), do: {:error, :head_unreachable}

  # `Sixnet.Net.request/3` is the door — this module builds the request and
  # issues nothing itself. `retry: false` and a bounded `receive_timeout`
  # because all five calls are on somebody's critical path: the head's
  # registration transaction is open behind two of them, and Req would
  # otherwise wait for a response forever.
  defp issue(opts, request_options) do
    issue(opts, request_options, config())
  end

  # Req takes the pool timeout under `:finch`, and refuses `:finch` beside
  # `:connect_options`, so with a pool timeout the connect options go in as
  # the pool's `:conn_opts`.
  defp transport_options(opts) do
    connect = Keyword.take(opts, [:connect_options])

    case Keyword.fetch(opts, :pool_timeout) do
      {:ok, timeout} ->
        conn_opts = Keyword.get(connect, :connect_options, [])

        [
          finch:
            [pool_timeout: timeout] ++ if(conn_opts == [], do: [], else: [conn_opts: conn_opts])
        ]

      :error ->
        connect
    end
  end

  defp issue(opts, request_options, settings) do
    base_url = Keyword.fetch!(settings, :base_url)

    base =
      Req.new(
        [
          base_url: base_url,
          auth: {:bearer, Keyword.fetch!(settings, :api_key)},
          receive_timeout: Keyword.get(opts, :receive_timeout, @receive_timeout_ms),
          retry: false
        ] ++ transport_options(opts) ++ request_options
      )

    request =
      case settings[:plug] do
        nil -> base
        plug -> Req.merge(base, plug: plug)
      end

    Net.request(%Net.Policy{allowed_urls: [base_url]}, nil, request)
  end

  defp config, do: Application.get_env(:sixnet, Sixnet.Overlay.Head, [])

  # `fetch!` and not `get`: a head with no base URL or no API key is a
  # deployment that was never finished, and a nil bearer silently reaching the
  # network is worse than a KeyError naming the setting.
  defp config!(key), do: Keyword.fetch!(config(), key)
end
