defmodule SixnetAccountsWeb.ReturnTo do
  @moduledoc """
  Where to go after signing in, as a name and never as a URL.

  Only these names lead anywhere, each to one fixed path, and anything else is
  `home`. So no link to us can send somebody on to another site. A page that is
  added later adds its name here.
  """

  use SixnetAccountsWeb, :verified_routes

  @names ~w(home account invites delete)

  @doc "The name, if it is one of ours, and otherwise `home`."
  @spec name(term()) :: String.t()
  def name(name) when name in @names, do: name
  def name(_other), do: "home"

  @spec path(term()) :: String.t()
  def path("account"), do: ~p"/account"
  # The invitation itself is kept in the browser's session, not here.
  def path("invites"), do: ~p"/invites/confirm"
  def path("delete"), do: ~p"/account/delete"
  def path(_home), do: ~p"/"
end
