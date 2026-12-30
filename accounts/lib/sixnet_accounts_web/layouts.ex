defmodule SixnetAccountsWeb.Layouts do
  use SixnetAccountsWeb, :html

  embed_templates "layouts/*"

  # Pages that show a workspace get the wide console; every other page (signing
  # in, approving a device, an invitation, a problem) is one focused card.
  @console [
    {SixnetAccountsWeb.HomeHTML, "show.html"},
    {SixnetAccountsWeb.DevicesHTML, "show.html"},
    {SixnetAccountsWeb.OrgHTML, "show.html"},
    {SixnetAccountsWeb.ApprovalHTML, "show.html"},
    {SixnetAccountsWeb.PolicyHTML, "show.html"},
    {SixnetAccountsWeb.InspectionHTML, "check.html"},
    {SixnetAccountsWeb.InspectionHTML, "refusals.html"},
    {SixnetAccountsWeb.InspectionHTML, "activity.html"},
    {SixnetAccountsWeb.AccountHTML, "show.html"}
  ]

  @doc """
  The page's shell, `"console"` or `"auth"`. A page may choose with a `:shell`
  assign; otherwise it follows from the template, and anything unknown is a card.
  """
  def shell(assigns) do
    case assigns[:shell] do
      shell when shell in ["console", "auth"] -> shell
      _other -> shell_for(assigns[:conn])
    end
  end

  defp shell_for(%Plug.Conn{private: private}) do
    view =
      case private[:phoenix_view] do
        %{} = views -> views["html"]
        view -> view
      end

    if {view, private[:phoenix_template]} in @console, do: "console", else: "auth"
  end

  defp shell_for(_conn), do: "auth"

  @doc "Which part of the top bar's navigation the page belongs to."
  def section(%{conn: %Plug.Conn{request_path: "/account" <> _rest}}), do: :account
  def section(%{conn: %Plug.Conn{request_path: "/"}}), do: :overview
  def section(%{conn: %Plug.Conn{request_path: "/orgs/" <> _rest}}), do: :overview
  def section(%{conn: %Plug.Conn{request_path: "/devices/" <> _rest}}), do: :overview
  def section(_assigns), do: nil
end
