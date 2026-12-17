defmodule SixnetAccounts.GitHubStub do
  @moduledoc """
  Stubs GitHub's OAuth and REST endpoints via `Req.Test` for tests.
  """

  import ExUnit.Assertions

  alias SixnetAccounts.Accounts.GitHub.Client

  @doc "Enables GitHub OAuth for the current test and restores previous config on exit."
  def enable!(opts \\ []) do
    previous = Application.get_env(:sixnet_accounts, Client)

    updated =
      Keyword.merge(previous || [],
        client_id: Keyword.get(opts, :client_id, "gh-client-id"),
        client_secret: Keyword.get(opts, :client_secret, "gh-client-secret-super-secret"),
        oauth_url: Keyword.get(opts, :oauth_url, "https://github.test"),
        api_url: Keyword.get(opts, :api_url, "https://api.github.test"),
        timeout_ms: 5_000,
        plug: {Req.Test, Client}
      )

    Application.put_env(:sixnet_accounts, Client, updated)

    ExUnit.Callbacks.on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:sixnet_accounts, Client)
      else
        Application.put_env(:sixnet_accounts, Client, previous)
      end
    end)

    :ok
  end

  @doc """
  Installs a `Req.Test` stub for GitHub OAuth token exchange, `/user`, and `/user/emails`.

  Options:
    * `:user_id` - numeric GitHub user id (default `42_001`)
    * `:access_token` - token returned by `/login/oauth/access_token`
    * `:emails` - list of email maps returned by `/user/emails`
    * `:forbid_emails` - if true, fails the test if `/user/emails` is requested
    * `:expected_challenge` - if given, verifies PKCE S256 `code_verifier` matches it
    * `:expected_redirect_uri` - if given, verifies `redirect_uri` sent to token endpoint
    * `:token_response` - `{status, body}` override for token exchange
    * `:user_response` - `{status, body}` override for `/user`
    * `:emails_response` - `{status, body}` override for `/user/emails`
  """
  def stub!(opts \\ []) do
    access_token = Keyword.get(opts, :access_token, "gho_test_access_token_secret")
    user_id = Keyword.get(opts, :user_id, 42_001)
    emails = Keyword.get(opts, :emails, [])
    forbid_emails? = Keyword.get(opts, :forbid_emails, false)
    expected_challenge = Keyword.get(opts, :expected_challenge)
    expected_redirect_uri = Keyword.get(opts, :expected_redirect_uri)
    notify = Keyword.get(opts, :notify)

    Req.Test.stub(Client, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/login/oauth/access_token"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          form = URI.decode_query(body)
          if notify, do: send(notify, {:github_request, :token, form})

          if expected_challenge do
            verifier = form["code_verifier"]
            assert is_binary(verifier) and verifier != ""
            computed = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
            assert computed == expected_challenge
          end

          if expected_redirect_uri do
            assert form["redirect_uri"] == expected_redirect_uri
          end

          {status, payload} =
            Keyword.get(opts, :token_response, {200, %{"access_token" => access_token}})

          conn |> Plug.Conn.put_status(status) |> Req.Test.json(payload)

        {"GET", "/user"} ->
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> access_token]
          if notify, do: send(notify, {:github_request, :user})

          {status, payload} =
            Keyword.get(opts, :user_response, {200, %{"id" => user_id, "login" => "octocat"}})

          conn |> Plug.Conn.put_status(status) |> Req.Test.json(payload)

        {"GET", "/user/emails"} ->
          if forbid_emails?, do: flunk("expected /user/emails NOT to be called")
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> access_token]
          if notify, do: send(notify, {:github_request, :emails})

          {status, payload} = Keyword.get(opts, :emails_response, {200, emails})
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(payload)
      end
    end)
  end

  @doc "Extracts query params from a GitHub authorize URL."
  def authorize_params(url) do
    uri = URI.parse(url)
    URI.decode_query(uri.query || "")
  end
end
