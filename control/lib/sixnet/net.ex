defmodule Sixnet.Net do
  @moduledoc """
  The one way this service makes an outbound HTTP request.

  Every request names the URLs it may go to, and a request to anywhere else is
  refused before it is sent. Redirects are never followed, so an allowed host
  cannot hand the request, and the bearer on it, to another one.

  6net only calls its own parts: the head, the relay's metrics and the
  gateway. Each is a URL an operator configured, so the policy is that URL.
  """

  alias Sixnet.Net.Policy

  defmodule RefusedError do
    @moduledoc "Raised in an error tuple when a request is outside its policy."
    defexception [:message]
  end

  @doc """
  Issues `req` if its URL is under one of `policy.allowed_urls`.

  Returns Req's own `{:ok, %Req.Response{}}` or `{:error, exception}`. A
  refused request is `{:error, %Sixnet.Net.RefusedError{}}`. The second
  argument is reserved for a credential and must be `nil`.
  """
  @spec request(Policy.t(), nil, Req.Request.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def request(%Policy{} = policy, nil, %Req.Request{} = req) do
    url = target(req)

    if Policy.allows?(policy, url) do
      req |> Req.merge(redirect: false) |> Req.request()
    else
      {:error, %RefusedError{message: "#{url} is not a destination this request may use"}}
    end
  end

  # Req joins `:base_url` to a relative URL only when the request runs, so
  # the same join is done here first: the check must see where it will go.
  defp target(%Req.Request{url: %URI{scheme: nil} = url, options: %{base_url: base}})
       when is_binary(base) do
    joined = String.trim_trailing(base, "/") <> "/" <> String.trim_leading(url.path || "", "/")
    if url.query, do: joined <> "?" <> url.query, else: joined
  end

  defp target(%Req.Request{url: url}), do: URI.to_string(url)
end
