defmodule SixnetAccountsWeb.OrgHTML do
  use SixnetAccountsWeb, :html

  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites

  embed_templates "org_html/*"

  defdelegate status(status), to: SixnetAccountsWeb.HomeHTML

  def day(at), do: Calendar.strftime(at, "%-d %B %Y")

  @doc "What to tell a person whose change was refused."
  def problem(:not_owner), do: "Only an owner can do that."

  def problem(:last_owner),
    do: "An organisation needs an owner. Make somebody else an owner first, or close it."

  def problem(:personal), do: "Your personal organisation cannot be shared, left or closed."
  def problem(:org_closed), do: "This organisation is closed."

  def problem(:invalid_name),
    do: "A name has 1 to 64 characters, and no /, : or line break."

  def problem(:too_many_orgs),
    do: "You can own #{Orgs.owned_limit()} organisations besides your own. Close one first."

  def problem(:no_networks_left_today),
    do: "No more organisations can be made today. Try again tomorrow."

  def problem(:invalid_email), do: "That is not an email address."
  def problem(:already_member), do: "That address is already a member."

  def problem(:too_many_invites),
    do: "This organisation has as many open invitations as it may. Revoke one first."

  def problem(:org_full),
    do: "This organisation has #{Orgs.member_limit()} members, the most it can have."

  def problem({:rate_limited, seconds}),
    do: "You have sent as many invitations as you may today. Try again in #{hours(seconds)}."

  def problem(:account_closed), do: "Your account is closed."
  def problem(:invalid_role), do: "A member is an owner or a member."
  def problem(_not_found), do: "There is nobody like that here."

  defp hours(seconds) when seconds <= 3_600, do: "an hour"
  defp hours(seconds), do: "#{ceil(seconds / 3_600)} hours"

  def invite_days, do: Invites.days()
end
