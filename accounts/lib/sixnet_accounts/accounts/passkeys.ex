defmodule SixnetAccounts.Accounts.Passkeys do
  @moduledoc """
  WebAuthn passkey registration, sign-in and management.

  Enforces the section 2 rules:

    * RP ID is the exact host of this service's origin (e.g. `account.6net.io`),
      never the wider `6net.io` domain.
    * Challenges are 32 random bytes, tied to one purpose and one browser,
      valid for 5 minutes and consumed atomically by `DELETE ... RETURNING`.
    * Registration and removal require a sign-in within the last 10 minutes
      and email the account. An account may hold at most 10 passkeys.
    * Only discoverable credentials with user presence, user verification and
      ES256 (-7), EdDSA (-8) or RS256 (-257) keys are accepted, with exact
      non-cross-origin checks.
    * Sign counts are checked and updated in one atomic `UPDATE ... WHERE`.
      A non-increasing count (when either stored or received is > 0) refuses
      that sign-in and emails the account; a third such refusal in 24 hours
      suspends the passkey.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Passkey
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.Accounts.WebauthnChallenge
  alias SixnetAccounts.Mailer
  alias SixnetAccounts.RateLimit
  alias SixnetAccounts.Repo

  @challenge_minutes 5
  @challenge_bytes 32
  @max_passkeys 10
  @max_name_length 64
  @max_payload_bytes 32_768
  @counter_window_hours 24
  @counter_suspension_threshold 3
  @rp_name "6net"
  @forbidden_rp_ids ["6net.io"]
  # ES256 (-7), EdDSA (-8), RS256 (-257)
  @allowed_cose_algs [-7, -8, -257]

  @doc "Validates WebAuthn origin and RP ID at startup."
  @spec check!() :: :ok
  def check! do
    origin = origin()
    rp_id = rp_id()

    uri = URI.parse(origin)

    if uri.scheme not in ["http", "https"] or not present?(uri.host) or
         uri.path not in [nil, ""] or not is_nil(uri.query) or not is_nil(uri.fragment) or
         not is_nil(uri.userinfo) do
      raise ArgumentError, "WebAuthn origin is malformed: #{inspect(origin)}"
    end

    if not present?(rp_id) or rp_id =~ ~r/[\s\p{C}]/u do
      raise ArgumentError, "WebAuthn RP ID is malformed: #{inspect(rp_id)}"
    end

    rp_lower = String.downcase(rp_id)
    host_lower = String.downcase(uri.host)

    if rp_lower in @forbidden_rp_ids do
      raise ArgumentError,
            "WebAuthn RP ID must not be #{rp_lower} (it must be this service's exact host)"
    end

    if rp_lower != host_lower do
      raise ArgumentError,
            "WebAuthn RP ID #{inspect(rp_id)} must match the origin host #{inspect(uri.host)}"
    end

    :ok
  end

  @doc "The configured WebAuthn origin (e.g. `https://account.6net.io`)."
  @spec origin() :: String.t()
  def origin do
    case config()[:origin] do
      value when is_binary(value) and value != "" ->
        String.trim_trailing(value, "/")

      _unset ->
        endpoint_origin()
    end
  end

  @doc "The configured WebAuthn RP ID (e.g. `account.6net.io`)."
  @spec rp_id() :: String.t()
  def rp_id do
    case config()[:rp_id] do
      value when is_binary(value) and value != "" ->
        value

      _unset ->
        URI.parse(origin()).host
    end
  end

  @doc "Lists an account's passkeys, oldest first."
  @spec list(Account.t()) :: [Passkey.t()]
  def list(%Account{id: id}) do
    Repo.all(from(p in Passkey, where: p.account_id == ^id, order_by: [asc: p.inserted_at]))
  end

  @doc "Maximum passkeys an account may hold."
  @spec max_passkeys() :: pos_integer()
  def max_passkeys, do: @max_passkeys

  ## Registration

  @doc """
  Starts passkey registration for the signed-in account. Requires a fresh
  sign-in within the last 10 minutes.
  """
  @spec start_registration(Session.t(), binary()) ::
          {:ok, map()} | {:error, :reauth_required | :account_closed | :passkey_limit}
  def start_registration(%Session{} = session, browser_hash) when is_binary(browser_hash) do
    if not Accounts.fresh_session?(session) do
      {:error, :reauth_required}
    else
      with {:ok, account} <- Accounts.ensure_webauthn_handle(session.account) do
        existing = list(account)

        if length(existing) >= @max_passkeys do
          {:error, :passkey_limit}
        else
          challenge_bytes = :crypto.strong_rand_bytes(@challenge_bytes)
          now = DateTime.utc_now()

          Repo.insert!(%WebauthnChallenge{
            challenge: challenge_bytes,
            purpose: "register",
            browser_hash: browser_hash,
            account_id: account.id,
            session_id: session.id,
            return_to: "account",
            expires_at: DateTime.add(now, @challenge_minutes, :minute)
          })

          {:ok,
           %{
             "challenge" => Base.url_encode64(challenge_bytes, padding: false),
             "rp" => %{"id" => rp_id(), "name" => @rp_name},
             "user" => %{
               "id" => Base.url_encode64(account.webauthn_handle, padding: false),
               "name" => account.email,
               "displayName" => account.label || account.email
             },
             "pubKeyCredParams" =>
               Enum.map(@allowed_cose_algs, &%{"type" => "public-key", "alg" => &1}),
             "timeout" => @challenge_minutes * 60 * 1_000,
             "attestation" => "none",
             "authenticatorSelection" => %{
               "residentKey" => "required",
               "requireResidentKey" => true,
               "userVerification" => "required"
             },
             "excludeCredentials" =>
               Enum.map(existing, fn passkey ->
                 %{
                   "type" => "public-key",
                   "id" => Base.url_encode64(passkey.credential_id, padding: false)
                 }
               end)
           }}
        end
      end
    end
  end

  @doc """
  Verifies a WebAuthn registration response and stores the passkey.
  Requires a fresh sign-in within the last 10 minutes.
  """
  @spec finish_registration(Session.t(), binary() | nil, map(), String.t()) ::
          {:ok, Passkey.t()}
          | {:error,
             :reauth_required
             | :invalid_name
             | :invalid_challenge
             | :invalid_registration
             | :passkey_limit
             | :credential_already_registered
             | :account_closed
             | :session_mismatch}
          | RateLimit.refusal()
  def finish_registration(%Session{} = session, browser_hash, params, caller)
      when is_map(params) and is_binary(caller) do
    cond do
      not Accounts.fresh_session?(session) ->
        {:error, :reauth_required}

      true ->
        with :ok <- RateLimit.check(:failed_attempt_by_caller, caller),
             {:ok, name} <- validate_name(params["name"]) do
          case do_register(session, browser_hash, params, name) do
            {:ok, {account, passkey}} ->
              Mailer.send_passkey_added(account.email, passkey.name)
              {:ok, passkey}

            {:error, reason} = err ->
              if count_registration_failure?(reason) do
                RateLimit.hit(:failed_attempt_by_caller, caller)
              end

              err
          end
        end
    end
  end

  defp do_register(session, browser_hash, params, name) do
    with {:ok, client_data_raw} <- decode_b64_param(params["clientDataJSON"]),
         {:ok, attestation_bin} <- decode_b64_param(params["attestationObject"]),
         {:ok, {client_data, challenge_bytes}} <- parse_client_data_challenge(client_data_raw),
         {:ok, challenge} <-
           consume_challenge(challenge_bytes, "register", browser_hash,
             account_id: session.account_id,
             session_id: session.id
           ),
         :ok <- verify_client_data_fields(client_data, "webauthn.create", origin()),
         :ok <- precheck_attestation_object(attestation_bin),
         {:ok, {credential_id, cose_key, sign_count}} <-
           verify_registration(attestation_bin, client_data_raw, challenge.challenge) do
      persist_passkey(session, credential_id, cose_key, sign_count, name)
    end
  end

  defp verify_registration(attestation_bin, client_data_raw, challenge_bytes) do
    wax_challenge =
      Wax.new_registration_challenge(
        bytes: challenge_bytes,
        origin: origin(),
        rp_id: rp_id(),
        attestation: "none",
        trusted_attestation_types: [:none, :self, :basic, :uncertain, :attca, :anonca],
        verify_trust_root: false,
        user_verification: "required",
        allowed_cose_algs: @allowed_cose_algs,
        timeout: @challenge_minutes * 60
      )

    case Wax.register(attestation_bin, client_data_raw, wax_challenge) do
      {:ok,
       {%Wax.AuthenticatorData{
          sign_count: sign_count,
          attested_credential_data: %Wax.AttestedCredentialData{
            credential_id: credential_id,
            credential_public_key: cose_key
          }
        }, _attestation_result}}
      when is_binary(credential_id) and byte_size(credential_id) in 1..1023 ->
        if valid_cose_key?(cose_key) do
          {:ok, {credential_id, cose_key, sign_count}}
        else
          {:error, :invalid_registration}
        end

      _other ->
        {:error, :invalid_registration}
    end
  end

  defp persist_passkey(session, credential_id, cose_key, sign_count, name) do
    encoded_key = encode_cose_key(cose_key)

    Repo.transact(fn ->
      with {:ok, account} <- Accounts.lock_active(session.account_id),
           true <- Accounts.live_session?(session.id, account.id) || {:error, :session_mismatch} do
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
          "passkeys:" <> account.id
        ])

        count = Repo.aggregate(from(p in Passkey, where: p.account_id == ^account.id), :count)

        if count >= @max_passkeys do
          {:error, :passkey_limit}
        else
          %Passkey{}
          |> Changeset.change(
            account_id: account.id,
            credential_id: credential_id,
            public_key: encoded_key,
            sign_count: sign_count,
            name: name
          )
          |> Changeset.unique_constraint(:credential_id, name: :passkeys_credential_id_index)
          |> Repo.insert()
          |> case do
            {:ok, passkey} -> {:ok, {account, passkey}}
            {:error, _changeset} -> {:error, :credential_already_registered}
          end
        end
      end
    end)
  end

  ## Authentication

  @doc "Starts a discoverable passkey sign-in ceremony bound to `browser_hash`."
  @spec start_authentication(binary(), String.t(), String.t()) ::
          {:ok, map()} | RateLimit.refusal()
  def start_authentication(browser_hash, return_to, caller)
      when is_binary(browser_hash) and is_binary(return_to) and is_binary(caller) do
    with :ok <- RateLimit.check(:failed_attempt_by_caller, caller) do
      challenge_bytes = :crypto.strong_rand_bytes(@challenge_bytes)
      now = DateTime.utc_now()

      Repo.insert!(%WebauthnChallenge{
        challenge: challenge_bytes,
        purpose: "sign_in",
        browser_hash: browser_hash,
        return_to: return_to,
        expires_at: DateTime.add(now, @challenge_minutes, :minute)
      })

      {:ok,
       %{
         "challenge" => Base.url_encode64(challenge_bytes, padding: false),
         "rpId" => rp_id(),
         "timeout" => @challenge_minutes * 60 * 1_000,
         "userVerification" => "required",
         "allowCredentials" => []
       }}
    end
  end

  @doc """
  Verifies a WebAuthn assertion, checks and atomically advances the sign count,
  and begins a new session.
  """
  @spec finish_authentication(binary() | nil, map(), String.t()) ::
          {:ok, Accounts.signed_in()}
          | {:error,
             :invalid_passkey
             | :passkey_suspended
             | :sign_count_mismatch
             | :account_closed}
          | RateLimit.refusal()
  def finish_authentication(browser_hash, params, caller)
      when is_map(params) and is_binary(caller) do
    with :ok <- RateLimit.check(:failed_attempt_by_caller, caller) do
      case do_authenticate(browser_hash, params) do
        {:ok, signed_in} ->
          {:ok, signed_in}

        {:error, :account_closed} ->
          {:error, :account_closed}

        {:error, _reason} = err ->
          RateLimit.hit(:failed_attempt_by_caller, caller)
          err
      end
    end
  end

  defp do_authenticate(browser_hash, params) do
    with {:ok, credential_id} <- decode_b64_param(params["credentialId"] || params["id"]),
         {:ok, auth_data_bin} <- decode_b64_param(params["authenticatorData"]),
         {:ok, signature} <- decode_b64_param(params["signature"]),
         {:ok, client_data_raw} <- decode_b64_param(params["clientDataJSON"]),
         {:ok, user_handle} <- decode_b64_param(params["userHandle"]),
         {:ok, {client_data, challenge_bytes}} <- parse_client_data_challenge(client_data_raw),
         {:ok, challenge} <- consume_challenge(challenge_bytes, "sign_in", browser_hash, []),
         :ok <- verify_client_data_fields(client_data, "webauthn.get", origin()),
         {:ok, passkey} <- load_passkey_for_auth(credential_id, user_handle),
         {:ok, cose_key} <- decode_cose_key(passkey.public_key),
         {:ok, auth_data} <-
           verify_assertion(
             credential_id,
             auth_data_bin,
             signature,
             client_data_raw,
             challenge.challenge,
             cose_key
           ) do
      advance_sign_count_and_sign_in(passkey, auth_data.sign_count, challenge.return_to)
    else
      {:error, :invalid_challenge} -> {:error, :invalid_passkey}
      {:error, :invalid_registration} -> {:error, :invalid_passkey}
      {:error, reason} -> {:error, reason}
    end
  end

  defp load_passkey_for_auth(credential_id, user_handle) do
    case Repo.one(
           from(p in Passkey,
             where: p.credential_id == ^credential_id,
             preload: [:account]
           )
         ) do
      nil ->
        {:error, :invalid_passkey}

      %Passkey{suspended_at: suspended_at} when not is_nil(suspended_at) ->
        {:error, :passkey_suspended}

      %Passkey{account: %Account{webauthn_handle: handle} = account} = passkey ->
        cond do
          not matching_handle?(user_handle, handle) ->
            {:error, :invalid_passkey}

          account.state != :active ->
            {:error, :account_closed}

          true ->
            {:ok, passkey}
        end
    end
  end

  defp matching_handle?(provided, stored)
       when is_binary(provided) and is_binary(stored) and byte_size(stored) > 0 and
              byte_size(provided) == byte_size(stored) do
    Plug.Crypto.secure_compare(provided, stored)
  end

  defp matching_handle?(_provided, _stored), do: false

  defp verify_assertion(
         credential_id,
         auth_data_bin,
         signature,
         client_data_raw,
         challenge_bytes,
         cose_key
       ) do
    wax_challenge =
      Wax.new_authentication_challenge(
        bytes: challenge_bytes,
        origin: origin(),
        rp_id: rp_id(),
        user_verification: "required",
        allowed_cose_algs: @allowed_cose_algs,
        timeout: @challenge_minutes * 60
      )

    case Wax.authenticate(
           credential_id,
           auth_data_bin,
           signature,
           client_data_raw,
           wax_challenge,
           [{credential_id, cose_key}]
         ) do
      {:ok, auth_data} -> {:ok, auth_data}
      {:error, _error} -> {:error, :invalid_passkey}
    end
  end

  # Atomic sign-count check & update in one UPDATE ... WHERE statement.
  # Zero both times is accepted (synced passkeys). Otherwise received must exceed stored.
  defp advance_sign_count_and_sign_in(passkey, received_count, return_to) do
    now = DateTime.utc_now()

    result =
      Repo.transact(fn ->
        with {:ok, account} <- Accounts.lock_active(passkey.account_id) do
          {updated, _} =
            Repo.update_all(
              from(p in Passkey,
                where:
                  p.id == ^passkey.id and
                    is_nil(p.suspended_at) and
                    ((p.sign_count == 0 and ^received_count == 0) or
                       ^received_count > p.sign_count)
              ),
              set: [sign_count: received_count, last_used_at: now, updated_at: now]
            )

          if updated == 1 do
            {_session, session_token} = Accounts.start_session(account, "passkey")
            {:ok, %{account: account, session_token: session_token, return_to: return_to}}
          else
            {:error, :counter_or_suspended}
          end
        end
      end)

    case result do
      {:ok, signed_in} ->
        {:ok, signed_in}

      {:error, :account_closed} ->
        {:error, :account_closed}

      {:error, :counter_or_suspended} ->
        record_counter_failure(passkey.id, now)
    end
  end

  defp record_counter_failure(passkey_id, now) do
    cutoff = DateTime.add(now, -@counter_window_hours, :hour)

    outcome =
      Repo.transact(fn ->
        case Repo.one(from(p in Passkey, where: p.id == ^passkey_id, lock: "FOR UPDATE")) do
          nil ->
            {:ok, :gone}

          %Passkey{suspended_at: suspended_at} when not is_nil(suspended_at) ->
            {:ok, :already_suspended}

          %Passkey{} = passkey ->
            account = Repo.get!(Account, passkey.account_id)

            recent =
              passkey.counter_failure_ats
              |> Enum.filter(&(DateTime.compare(&1, cutoff) == :gt))
              |> Kernel.++([now])

            count = length(recent)
            suspended_at = if count >= @counter_suspension_threshold, do: now, else: nil

            passkey
            |> Changeset.change(
              counter_failures: count,
              counter_failure_ats: recent,
              suspended_at: suspended_at
            )
            |> Repo.update!()

            {:ok, {:recorded, account.email, passkey.name, not is_nil(suspended_at)}}
        end
      end)

    case outcome do
      {:ok, :gone} ->
        {:error, :invalid_passkey}

      {:ok, :already_suspended} ->
        {:error, :passkey_suspended}

      {:ok, {:recorded, email, name, suspended?}} ->
        if is_binary(email), do: Mailer.send_passkey_counter_alert(email, name, suspended?)
        {:error, if(suspended?, do: :passkey_suspended, else: :sign_count_mismatch)}
    end
  end

  ## Removal

  @doc """
  Removes one of the account's passkeys and emails the account.
  Requires a sign-in within the last 10 minutes.
  """
  @spec remove(Session.t(), term()) ::
          :ok | {:error, :reauth_required | :not_found | :account_closed | :session_mismatch}
  def remove(%Session{} = session, passkey_id) do
    if not Accounts.fresh_session?(session) do
      {:error, :reauth_required}
    else
      with {:ok, uuid} <- cast_uuid(passkey_id) do
        result =
          Repo.transact(fn ->
            with {:ok, account} <- Accounts.lock_active(session.account_id),
                 true <-
                   Accounts.live_session?(session.id, account.id) || {:error, :session_mismatch} do
              query =
                from(p in Passkey,
                  where: p.id == ^uuid and p.account_id == ^account.id,
                  select: p
                )

              case Repo.delete_all(query) do
                {1, [passkey]} -> {:ok, {account, passkey}}
                {0, _none} -> {:error, :not_found}
              end
            end
          end)

        case result do
          {:ok, {account, passkey}} ->
            Mailer.send_passkey_removed(account.email, passkey.name)
            :ok

          {:error, _reason} = err ->
            err
        end
      end
    end
  end

  ## Helpers

  # Single atomic DELETE ... RETURNING so a challenge works once even under concurrent races.
  defp consume_challenge(challenge_bytes, purpose, browser_hash, opts)
       when is_binary(challenge_bytes) and byte_size(challenge_bytes) == @challenge_bytes and
              is_binary(browser_hash) do
    now = DateTime.utc_now()

    query =
      from(c in WebauthnChallenge,
        where:
          c.challenge == ^challenge_bytes and
            c.purpose == ^purpose and
            c.browser_hash == ^browser_hash and
            c.expires_at > ^now,
        select: c
      )

    query =
      case {opts[:account_id], opts[:session_id]} do
        {nil, nil} ->
          query

        {account_id, session_id} ->
          from(c in query, where: c.account_id == ^account_id and c.session_id == ^session_id)
      end

    case Repo.delete_all(query) do
      {1, [challenge]} -> {:ok, challenge}
      {0, _none} -> {:error, :invalid_challenge}
    end
  end

  defp consume_challenge(_challenge_bytes, _purpose, _browser_hash, _opts),
    do: {:error, :invalid_challenge}

  # Extracts and decodes the challenge before consuming it, then validates
  # type, exact origin and non-cross-origin before touching Wax (which does not
  # check crossOrigin and raises on unexpected type/base64 values).
  defp parse_client_data_challenge(raw) do
    with {:ok, data} when is_map(data) <- Jason.decode(raw),
         challenge_b64 when is_binary(challenge_b64) <- data["challenge"],
         {:ok, <<challenge_bytes::binary-size(@challenge_bytes)>>} <-
           Base.url_decode64(challenge_b64, padding: false) do
      {:ok, {data, challenge_bytes}}
    else
      _invalid -> {:error, :invalid_registration}
    end
  end

  defp verify_client_data_fields(data, expected_type, expected_origin) do
    if data["type"] == expected_type and data["origin"] == expected_origin and
         Map.get(data, "crossOrigin", false) === false do
      :ok
    else
      {:error, :invalid_registration}
    end
  end

  defp precheck_attestation_object(bin) do
    case CBOR.decode(bin) do
      {:ok, %{"fmt" => fmt, "authData" => auth_data, "attStmt" => att_stmt}, ""}
      when is_binary(fmt) and is_map(att_stmt) ->
        if match?(%CBOR.Tag{tag: :bytes, value: v} when is_binary(v), auth_data) or
             is_binary(auth_data) do
          :ok
        else
          {:error, :invalid_registration}
        end

      _other ->
        {:error, :invalid_registration}
    end
  rescue
    _error -> {:error, :invalid_registration}
  end

  # Strict COSE key validation for ES256 (-7), EdDSA (-8), and RS256 (-257).
  defp valid_cose_key?(%{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y})
       when is_binary(x) and byte_size(x) == 32 and is_binary(y) and byte_size(y) == 32,
       do: true

  defp valid_cose_key?(%{1 => 1, 3 => -8, -1 => 6, -2 => x})
       when is_binary(x) and byte_size(x) == 32,
       do: true

  defp valid_cose_key?(%{1 => 1, 3 => -8, -1 => 7, -2 => x})
       when is_binary(x) and byte_size(x) == 57,
       do: true

  defp valid_cose_key?(%{1 => 3, 3 => -257, -1 => n, -2 => e})
       when is_binary(n) and byte_size(n) >= 128 and is_binary(e) and byte_size(e) >= 1,
       do: true

  defp valid_cose_key?(_other), do: false

  defp encode_cose_key(cose_key) do
    cose_key
    |> Map.new(fn
      {k, v} when is_binary(v) -> {k, %CBOR.Tag{tag: :bytes, value: v}}
      kv -> kv
    end)
    |> CBOR.encode()
  end

  defp decode_cose_key(bin) when is_binary(bin) do
    with {:ok, raw_map, ""} when is_map(raw_map) <- CBOR.decode(bin) do
      cose_key =
        Map.new(raw_map, fn
          {k, %CBOR.Tag{tag: :bytes, value: v}} -> {k, v}
          kv -> kv
        end)

      if valid_cose_key?(cose_key), do: {:ok, cose_key}, else: {:error, :invalid_passkey}
    else
      _other -> {:error, :invalid_passkey}
    end
  rescue
    _error -> {:error, :invalid_passkey}
  end

  defp decode_b64_param(value)
       when is_binary(value) and value != "" and byte_size(value) <= @max_payload_bytes do
    case Base.url_decode64(value, padding: false) do
      {:ok, decoded} when byte_size(decoded) > 0 -> {:ok, decoded}
      _error -> {:error, :invalid_registration}
    end
  end

  defp decode_b64_param(_other), do: {:error, :invalid_registration}

  defp validate_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed != "" and String.length(trimmed) <= @max_name_length and
         not (trimmed =~ ~r/\p{C}/u) do
      {:ok, trimmed}
    else
      {:error, :invalid_name}
    end
  end

  defp validate_name(_other), do: {:error, :invalid_name}

  defp cast_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_uuid(_other), do: {:error, :not_found}

  defp count_registration_failure?(reason)
       when reason in [:reauth_required, :passkey_limit, :invalid_name, :account_closed],
       do: false

  defp count_registration_failure?(_reason), do: true

  defp endpoint_origin do
    endpoint_cfg = Application.get_env(:sixnet_accounts, SixnetAccountsWeb.Endpoint, [])
    url_cfg = Keyword.get(endpoint_cfg, :url, [])
    scheme = Keyword.get(url_cfg, :scheme, "http")
    host = Keyword.get(url_cfg, :host, "localhost")
    port = Keyword.get(url_cfg, :port)

    case {scheme, port} do
      {"https", nil} -> "https://#{host}"
      {"https", 443} -> "https://#{host}"
      {"http", nil} -> "http://#{host}"
      {"http", 80} -> "http://#{host}"
      {s, p} -> "#{s}://#{host}:#{p}"
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp config, do: Application.get_env(:sixnet_accounts, __MODULE__, [])
end
