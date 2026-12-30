defmodule SixnetAccountsWeb.ApprovalHTML do
  use SixnetAccountsWeb, :html

  embed_templates "approval_html/*"

  @doc "What to say of the setting once it is turned."
  def turned("on"), do: "New devices now wait here until an owner lets them in."
  def turned("off"), do: "New devices no longer wait. Those that did are coming in."

  @doc "What to say of a device that was let in."
  def let_in,
    do: "The device was let in. The organisation's page lists it once it has an address."

  @doc "What to tell a person whose change was not made, or may not have been."
  def problem(:forbidden), do: "Only an owner can do that."
  def problem(:personal), do: "Your personal organisation takes in every device of yours."
  def problem(:org_not_ready), do: "This organisation's network is not ready yet."
  def problem(:no_such_device), do: "Nothing was changed. That is no device of a member's here."

  def problem(:claim_changed),
    do: "Nothing was changed. This device was signed in again since you opened the page."

  def problem(:not_a_member),
    do: "Nothing was changed. Its person has not finished joining. Try again in a moment."

  def problem(:not_a_persons_device), do: "Nothing was changed. This is not a person's device."
  def problem(:network_closed), do: "Nothing was changed. This organisation's network is closed."

  def problem(:no_gateway),
    do:
      "Nothing was changed. This organisation's network cannot take devices in right now. " <>
        "Try again later."

  def problem(:unsure),
    do: "6net did not say whether this was done, so it may have been. Look again in a moment."

  def problem(_refused), do: "Nothing was changed. 6net could not do that right now."
end
