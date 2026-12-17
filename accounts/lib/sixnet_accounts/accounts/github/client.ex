defmodule SixnetAccounts.Accounts.GitHub.Client do
  @moduledoc """
  The only place that talks to GitHub over HTTP.

  GitHub OAuth is disabled when neither `GITHUB_CLIENT_ID` nor
  `GITHUB_CLIENT_SECRET` is set. Half-configured or malformed settings stop the
  service at startup rather than failing closed at the first sign-in.
  """

  @default_oauth_url "https://github.com"
  @default_api_url "https://api.github.com"
  @default_timeout_ms 10_000

  @doc "Raises if GitHub OAuth settings are half-configured or malformed."
  @spec check!() :: :ok
  def check! do
    cfg = config()
    client_id = normalize_blank(cfg[:client_id])
    client_secret = normalize_blank(cfg[:client_secret])

    case {client_id, client_secret} do
      {nil, nil} ->
        :ok

      {nil, _secret} ->
        raise ArgumentError,
              "GITHUB_CLIENT_ID is missing while GITHUB_CLIENT_SECRET is set. " <>
                "Set both or leave both empty."

      {_id, nil} ->
        raise ArgumentError,
              "GITHUB_CLIENT_SECRET is missing while GITHUB_CLIENT_ID is set. " <>
                "Set both or leave both empty."

      {id, secret} ->
        validate_token!(id, "GITHUB_CLIENT_ID")
        validate_token!(secret, "GITHUB_CLIENT_SECRET")
        validate_url!(oauth_url(cfg), "GitHub OAuth URL", cfg[:plug])
        validate_url!(api_url(cfg), "GitHub API URL", cfg[:plug])
        :ok
    end
  end

  @doc "Whether GitHub sign-in and connecting are configured."
  @spec enabled?() :: boolean()
  def enabled? do
    cfg = config()
    present?(cfg[:client_id]) and present?(cfg[:client_secret])
  end

  @doc "Builds the GitHub authorization URL with PKCE (S256) and `user:email` scope."
  @spec authorize_url(String.t(), String.t(), String.t()) :: String.t()
  def authorize_url(state, pkce_verifier, redirect_uri)
      when is_binary(state) and is_binary(pkce_verifier) and is_binary(redirect_uri) do
    cfg = config()
    code_challenge = Base.url_encode64(:crypto.hash(:sha256, pkce_verifier), padding: false)

    query =
      URI.encode_query([
        {"client_id", cfg[:client_id]},
        {"redirect_uri", redirect_uri},
        {"scope", "user:email"},
        {"state", state},
        {"code_challenge", code_challenge},
        {"code_challenge_method", "S256"}
      ])

    String.trim_trailing(oauth_url(cfg), "/") <> "/login/oauth/authorize?" <> query
  end

  @doc "Exchanges an authorization code and PKCE verifier for a short-lived access token."
  @spec exchange_code(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :oauth_exchange_failed}
  def exchange_code(code, pkce_verifier, redirect_uri) do
    cfg = config()
    url = String.trim_trailing(oauth_url(cfg), "/") <> "/login/oauth/access_token"

    body = [
      client_id: cfg[:client_id],
      client_secret: cfg[:client_secret],
      code: code,
      redirect_uri: redirect_uri,
      code_verifier: pkce_verifier
    ]

    case send_request(:post, url, [{"accept", "application/json"}], [form: body], cfg) do
      {:ok, 200, %{"access_token" => token} = payload}
      when is_binary(token) and token != "" and not is_map_key(payload, "error") ->
        {:ok, token}

      _failure ->
        {:error, :oauth_exchange_failed}
    end
  end

  @doc "Reads the authenticated GitHub user's numeric id."
  @spec fetch_user(String.t()) :: {:ok, %{id: pos_integer()}} | {:error, :github_api_failed}
  def fetch_user(access_token) when is_binary(access_token) do
    cfg = config()
    url = String.trim_trailing(api_url(cfg), "/") <> "/user"

    case send_request(:get, url, api_headers(access_token), [], cfg) do
      {:ok, 200, %{"id" => id}} when is_integer(id) and id > 0 ->
        {:ok, %{id: id}}

      _failure ->
        {:error, :github_api_failed}
    end
  end

  @doc "Reads the authenticated GitHub user's email records."
  @spec fetch_emails(String.t()) :: {:ok, [map()]} | {:error, :github_api_failed}
  def fetch_emails(access_token) when is_binary(access_token) do
    cfg = config()
    url = String.trim_trailing(api_url(cfg), "/") <> "/user/emails"

    case send_request(:get, url, api_headers(access_token), [], cfg) do
      {:ok, 200, emails} when is_list(emails) ->
        {:ok, emails}

      _failure ->
        {:error, :github_api_failed}
    end
  end

  defp api_headers(access_token) do
    [
      {"authorization", "Bearer " <> access_token},
      {"accept", "application/vnd.github+json"},
      {"x-github-api-version", "2022-11-28"},
      {"user-agent", "6net-accounts"}
    ]
  end

  defp send_request(method, url, headers, extra_opts, cfg) do
    timeout_ms = cfg[:timeout_ms] || @default_timeout_ms

    options =
      [
        method: method,
        url: url,
        headers: headers,
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: timeout_ms,
        connect_options: [timeout: timeout_ms]
      ] ++ extra_opts

    options = if plug = cfg[:plug], do: [plug: plug] ++ options, else: options

    task =
      Task.async(fn ->
        case Req.request(options) do
          {:ok, %{status: status, body: body}} ->
            case Jason.decode(body) do
              {:ok, decoded} -> {:ok, status, decoded}
              {:error, _reason} -> {:error, :bad_json}
            end

          {:error, _reason} ->
            {:error, :no_answer}
        end
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _timeout -> {:error, :timeout}
    end
  end

  defp validate_token!(value, name) do
    if not is_binary(value) or value =~ ~r/[\s\p{C}]/u do
      raise ArgumentError,
            "#{name} is malformed (must not contain whitespace or control characters)"
    end
  end

  defp validate_url!(url, label, plug) do
    uri = URI.parse(url)
    allowed_schemes = if plug, do: ["https", "http"], else: ["https"]

    if uri.scheme not in allowed_schemes or not present?(uri.host) or
         not is_nil(uri.query) or not is_nil(uri.fragment) or not is_nil(uri.userinfo) do
      raise ArgumentError, "#{label} is malformed"
    end
  end

  defp oauth_url(cfg), do: cfg[:oauth_url] || @default_oauth_url
  defp api_url(cfg), do: cfg[:api_url] || @default_api_url

  defp normalize_blank(nil), do: nil
  defp normalize_blank(""), do: nil
  defp normalize_blank(value), do: value

  defp present?(value), do: is_binary(value) and value != ""

  defp config, do: Application.get_env(:sixnet_accounts, __MODULE__, [])
end
