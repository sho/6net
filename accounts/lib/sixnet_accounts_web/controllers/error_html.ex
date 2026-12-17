defmodule SixnetAccountsWeb.ErrorHTML do
  @moduledoc "The one page for every failure. It stands alone, so it needs nothing that may have failed."

  use SixnetAccountsWeb, :html

  embed_templates "error_html/*"

  def render(template, _assigns) do
    page(%{
      title: Phoenix.Controller.status_message_from_template(template),
      detail: detail(template)
    })
  end

  defp detail("403.html"),
    do: "This page was open for too long, or was opened twice. Go back, reload it and try again."

  defp detail("404.html"), do: "There is nothing at this address."
  defp detail("4" <> _rest), do: "We could not understand that request."

  defp detail(_template),
    do:
      "Something went wrong on our side. Nothing you did was lost if the page before said it was saved."
end
