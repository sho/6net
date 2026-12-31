defmodule SixnetAccountsWeb.InspectionHTML do
  use SixnetAccountsWeb, :html

  embed_templates "inspection_html/*"

  def at(at), do: Calendar.strftime(at, "%-d %B %Y, %H:%M UTC")

  @doc "What a device is called, where anybody knows."
  def called(%{name: name}), do: name || "a device"

  def chosen(devices, node_id),
    do: devices |> Enum.find(&(&1.node_id == node_id)) |> listed(devices)

  @doc "What one of a list of devices is called, with its address where another is called that too."
  def listed(device, devices) do
    if Enum.count(devices, &(&1.name == device.name)) > 1,
      do: "#{called(device)} at #{device.address}",
      else: called(device)
  end

  @doc "Why a connection is let through."
  def allowed_by(:policy), do: "The access policy allows it."
  def allowed_by(:same_owner), do: "Both devices are the same person's, and the port is shared."
  def allowed_by(:opened), do: "Access to that port was opened for this device."
  def allowed_by(nil), do: nil

  @doc "Why a connection is, or was, refused."
  def refused_for(:no_grant), do: "Nothing here allows it: no rule of the policy and no share."

  def refused_for(:port_not_declared),
    do: "The one device may reach the other, but not on this port."

  def refused_for(:grant_expired), do: "It was allowed, and that has ended."

  def refused_for(:claim_expired),
    do: "The sign-in of one of the two has expired. Running 6net login on it brings it back."

  def refused_for(:not_in_network), do: "One of the two has no address here any more."
  def refused_for(:network_closed), do: "This organisation's network is closed."

  def refused_for(:stale_filter),
    do: "It is allowed, and the device had not been told of that yet."

  def refused_for(:an_owners),
    do: "Nothing lets the one reach the other now. An owner of this organisation can see why."

  def refused_for(nil), do: "6net did not say why."

  @doc "One thing that happened, as a sentence."
  def happened(%{what: what, device: device}) do
    text = sentence(what, device || "a device")

    # A device's name is as its owner wrote it, also at the head of a sentence.
    if device && String.starts_with?(text, device) do
      text
    else
      {first, rest} = String.split_at(text, 1)
      String.upcase(first) <> rest
    end
  end

  defp sentence({"enrollment_events", type}, it), do: joining(type, it)
  defp sentence({"node_events", type}, it), do: device(type, it)
  defp sentence({"node_grant_events", type}, it), do: place(type, it)
  defp sentence({"node_service_events", "declared"}, it), do: "a port of #{it} was offered"
  defp sentence({"node_service_events", "approved"}, it), do: "a port of #{it} was shared"
  defp sentence({"node_service_events", "removed"}, it), do: "a port of #{it} is shared no more"
  defp sentence({"reach_grant_events", "granted"}, it), do: "access to #{it} was opened"
  defp sentence({"reach_grant_events", "revoked"}, it), do: "access to #{it} was taken away"
  defp sentence({"reach_grant_events", "expired"}, it), do: "access to #{it} ran out"
  defp sentence({"network_policy_events", "policy_set"}, _), do: "the access policy was saved"

  defp sentence({"network_policy_events", "policy_cleared"}, _),
    do: "the access policy was cleared"

  defp sentence({"place_decisions", type}, it), do: decision(type, it)
  defp sentence({"org_egress_events", _type}, _), do: "the network's exit was changed"
  defp sentence(_unknown, _it), do: "something else was changed"

  defp joining("minting", it), do: "a key for #{it} to join with was asked for"
  defp joining("issued", it), do: "a key for #{it} to join with was made"
  defp joining("registered", it), do: "#{it} joined with its key"
  defp joining("exchanged", it), do: "#{it} finished joining"
  defp joining("expired", it), do: "the key for #{it} to join with ran out"
  defp joining("refused", it), do: "#{it} was not let in with its key"
  defp joining("compromised", it), do: "the key for #{it} was used twice, and was ended"
  defp joining(_unknown, it), do: "something about #{it} joining was changed"

  defp device("enrolled", it), do: "#{it} was added to 6net"
  defp device("claimed", it), do: "#{it} was added"
  defp device("credential_issued", it), do: "#{it} was given its credential"
  defp device("renamed", it), do: "#{it} was renamed"
  defp device("key_rotated", it), do: "#{it} changed its key"
  defp device("key_expired", it), do: "the key of #{it} expired"
  defp device("updated", it), do: "6net was updated on #{it}"
  defp device("update_failed", it), do: "6net could not be updated on #{it}"
  defp device(ended, it) when ended in ["revoked", "claim_ended"], do: "#{it} was removed"
  defp device("claim_expiry_set", it), do: "the date #{it} is signed in until was set"
  defp device("claim_lapsed", it), do: "the sign-in of #{it} expired"
  defp device(_unknown, it), do: "something about #{it} was changed"

  defp place("granted", it), do: "#{it} was given an address here"
  defp place("deactivated", it), do: "#{it} lost its address here"
  defp place("reactivated", it), do: "#{it} was given its address here back"
  defp place("relabeled", it), do: "#{it} was given another name here"
  defp place("tags_set", it), do: "the tags of #{it} were changed"
  defp place(_unknown, it), do: "something about the address of #{it} was changed"

  defp decision("let_in", it), do: "#{it} was let in"
  defp decision("taken_out", it), do: "#{it} was taken out"
  defp decision("approval_on", _), do: "device approval was turned on"
  defp decision("approval_off", _), do: "device approval was turned off"
  defp decision(_unknown, _), do: "something was decided about devices"

  @doc "What to tell a person who was not answered."
  def problem(:forbidden), do: "Only an owner can see that."
  def problem(:org_not_ready), do: "This organisation's network is not ready yet."
  def problem(:choose_devices), do: "Choose two of the devices listed here."
  def problem(:same_device), do: "Choose two different devices."
  def problem(:not_yours), do: "One of the two devices has to be yours."
  def problem(:invalid_port), do: "A port is a number from 1 to 65535."
  def problem(:invalid_proto), do: "Choose TCP or UDP."

  def problem({:rate_limited, seconds}),
    do: "You have asked as often as you may for now. Try again in #{minutes(seconds)}."

  def problem(_no_answer), do: "6net could not answer that right now. Please try again."

  defp minutes(seconds) when seconds <= 60, do: "a minute"
  defp minutes(seconds), do: "#{ceil(seconds / 60)} minutes"
end
