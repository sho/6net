defmodule SixnetAccountsWeb.AccountHTML do
  use SixnetAccountsWeb, :html

  embed_templates "account_html/*"

  def time(at), do: Calendar.strftime(at, "%-d %B %Y, %H:%M UTC")

  def method_label("github"), do: "GitHub"
  def method_label("passkey"), do: "passkey"
  def method_label(_email), do: "email"
end
