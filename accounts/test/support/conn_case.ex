defmodule SixnetAccountsWeb.ConnCase do
  @moduledoc "For tests that send requests to the endpoint."

  use ExUnit.CaseTemplate

  import Phoenix.ConnTest
  import Plug.Conn

  @endpoint SixnetAccountsWeb.Endpoint

  using do
    quote do
      @endpoint SixnetAccountsWeb.Endpoint

      use SixnetAccountsWeb, :verified_routes

      import Ecto.Query
      import Phoenix.ConnTest
      import Plug.Conn
      import SixnetAccounts.DataCase, only: [age: 3, at_once: 2]
      import SixnetAccounts.Fixtures
      import SixnetAccountsWeb.ConnCase

      alias SixnetAccounts.ControlStub
      alias SixnetAccounts.Repo
    end
  end

  setup tags do
    SixnetAccounts.DataCase.setup_database(tags)
    {:ok, conn: build_conn()}
  end

  @doc "This browser, after signing in with a link sent to `email`."
  def sign_in(conn, email \\ SixnetAccounts.Fixtures.unique_email()) do
    conn |> post("/login/email", %{"token" => SixnetAccounts.Fixtures.link!(email)}) |> recycle()
  end

  @doc "A request from this address."
  def from_address(conn, address) do
    {:ok, ip} = address |> String.to_charlist() |> :inet.parse_address()
    %{conn | remote_ip: ip}
  end

  @doc "The value a response set a cookie to, with its options."
  def set_cookie(conn, name), do: conn.resp_cookies[name]

  def header(conn, name), do: conn |> get_resp_header(name) |> List.first()
end
