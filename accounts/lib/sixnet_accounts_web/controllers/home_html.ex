defmodule SixnetAccountsWeb.HomeHTML do
  use SixnetAccountsWeb, :html

  embed_templates "home_html/*"

  def status(:none),
    do: "Ready for your first device. Its addresses are set aside when one joins."

  def status(:in_force), do: "Active."
  def status(:taking_effect), do: "Saved, taking effect."
  def status(:no_room), do: "Waiting: there is no room for a new network at the moment."
  def status(:held), do: "Saved, not in effect yet."

  def seen(nil), do: "not seen lately"

  def seen(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> "last seen " <> Calendar.strftime(at, "%-d %B %Y, %H:%M UTC")
      _other -> "not seen lately"
    end
  end
end
