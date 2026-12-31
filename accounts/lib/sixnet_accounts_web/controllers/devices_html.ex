defmodule SixnetAccountsWeb.DevicesHTML do
  use SixnetAccountsWeb, :html

  embed_templates "devices_html/*"

  @doc "How a device stands in an organisation, to its person."
  def standing(:kept_out), do: "You keep it out"
  def standing({:in, address}), do: "In, at #{address}"

  def standing(:lapsed),
    do: "Its sign-in has expired. Run 6net login on the device to bring it back"

  def standing(:taken_out), do: "An owner took it out. An owner can let it back in"
  def standing(:waiting), do: "Waiting for an owner to let it in"

  def standing(:out),
    do:
      "Not in at the moment, and not because of you. " <>
        "If it does not come in soon, ask an owner of the organisation."

  def standing(:not_ready), do: "This organisation's network is not ready yet"
  def standing(:unknown), do: "6net could not tell right now how it stands here"

  @doc "What may be pressed for it there."
  def offered(%{changeable: :being_removed}, _standing), do: nil
  def offered(_device, :kept_out), do: :let_back
  def offered(%{changeable: :not_joined_yet}, _standing), do: nil
  def offered(_device, :not_ready), do: nil
  def offered(_device, _standing), do: :keep_out

  @doc "What to say of the organisations it is kept out of that its person is not in."
  def elsewhere(1),
    do:
      "You also keep it out of 1 organisation that you are not in now. " <>
        "That holds if you join it again."

  def elsewhere(count),
    do:
      "You also keep it out of #{count} organisations that you are not in now. " <>
        "That holds if you join them again."

  @doc "What to say of a device that is now kept out."
  def kept_out(org),
    do: "This device is out of #{org.name}, and stays out until you let it back in."

  @doc "What to say of a device that is no longer kept out."
  def let_back(org),
    do:
      "You no longer keep this device out of #{org.name}. It comes back in shortly, " <>
        "unless the organisation has it wait or has taken it out."

  @doc "What to tell a person whose change was not made, or may not have been."
  def problem(:personal), do: "Every device of yours is in your personal organisation."
  def problem(:org_not_ready), do: "This organisation's network is not ready yet."
  def problem(:being_removed), do: "Nothing was changed. This device is being removed."

  def problem(:not_joined_yet),
    do: "Nothing was changed. This device has not finished joining 6net. Try again in a moment."

  def problem(:claim_changed),
    do: "Nothing was changed. This device was signed in again since you opened the page."

  def problem(:claim_unknown),
    do: "Nothing was changed. 6net could not read this device right now. Try again in a moment."

  def problem(:unsure),
    do:
      "6net did not say whether this was done, so it may have been. " <>
        "This page shows how things are now. Look again in a moment."

  def problem(_refused), do: "Nothing was changed. 6net could not do that right now."
end
