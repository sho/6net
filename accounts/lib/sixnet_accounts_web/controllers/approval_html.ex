defmodule SixnetAccountsWeb.ApprovalHTML do
  use SixnetAccountsWeb, :html

  embed_templates "approval_html/*"

  @doc "What becomes of the devices that wait when approval is turned off, and how many they are."
  def when_off([]), do: "new devices come in by themselves. None is waiting now."
  def when_off([_one]), do: "the 1 device that is waiting comes in."

  def when_off([_one | _more] = waiting),
    do: "the #{length(waiting)} devices that are waiting come in."

  def when_off(:unknown),
    do: "the devices that are waiting come in. 6net could not count them right now."

  @doc "What to say of the setting once it is turned."
  def turned("on"), do: "New devices now wait here until an owner lets them in."

  def turned("off"), do: "New devices no longer wait. Those that did are coming in."

  @doc "What to say of a device that was let in."
  def let_in,
    do: "The device was let in. The organisation's page lists it once it has an address."

  @doc "What to say of a device that was taken out."
  def taken_out(org),
    do: "The device was taken out of #{org.name}. It stays out until an owner lets it back in."

  @doc "What to tell a person whose change was not made, or may not have been."
  def problem(:forbidden), do: "Only an owner can do that."
  def problem(:personal), do: "Your personal organisation takes in every device of yours."
  def problem(:org_not_ready), do: "This organisation's network is not ready yet."

  def problem(:no_such_device),
    do:
      "Nothing was changed. 6net did not find that device among the members' devices. " <>
        "If it has just joined, try again in a moment."

  # The same whatever the reason is that it is not there.
  def problem(:not_in),
    do:
      "Nothing was changed just now. That device is not in this organisation at the moment. " <>
        "If an owner took it out, it is listed under Taken out."

  def problem(:unread),
    do: "Nothing was changed. 6net could not read that device right now. Try again in a moment."

  def problem(:link_place),
    do:
      "Nothing was changed. This device is here by a link with another organisation. " <>
        "End the link instead."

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
    do:
      "6net did not say whether this was done, so it may have been. " <>
        "This page shows how things are now. Look again in a moment."

  def problem(_refused), do: "Nothing was changed. 6net could not do that right now."
end
