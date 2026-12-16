defmodule SixnetAccountsWeb.AccountHTML do
  use SixnetAccountsWeb, :html

  embed_templates "account_html/*"

  def time(at), do: Calendar.strftime(at, "%-d %B %Y, %H:%M UTC")
end
