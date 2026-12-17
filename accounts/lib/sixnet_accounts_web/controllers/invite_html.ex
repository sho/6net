defmodule SixnetAccountsWeb.InviteHTML do
  use SixnetAccountsWeb, :html

  embed_templates "invite_html/*"

  def day(at), do: Calendar.strftime(at, "%-d %B %Y")
end
