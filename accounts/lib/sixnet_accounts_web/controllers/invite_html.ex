defmodule SixnetAccountsWeb.InviteHTML do
  use SixnetAccountsWeb, :html

  embed_templates "invite_html/*"

  def day(at), do: Calendar.strftime(at, "%-d %B %Y")

  @doc "Whether there are devices to choose among."
  def listed?(%{devices: [_one | _more]}), do: true
  def listed?(_joining), do: false

  @doc "Whether the page could not be told what its person keeps out."
  def untold?(%{devices: :unknown}), do: true
  def untold?(_joining), do: false

  @doc "Whether a device's box is ticked: as its person left it, if they did."
  def ticked?(device, said) do
    case said[device.node_id] do
      # A tick that was there already does not outlast their keeping it out since.
      %{comes_in: true, kept_out: false} -> not device.kept_out
      %{comes_in: comes_in?, kept_out: shown} when shown != nil -> comes_in?
      _not_said -> not device.kept_out
    end
  end

  @doc "What the form says a device was shown as."
  def shown(%{choice: false}), do: "no_choice"
  def shown(%{kept_out: true}), do: "kept_out"
  def shown(_device), do: "in"

  @doc "What the page's form gave back, for it to be sent again as it was."
  def as_said(said) do
    for {node_id, %{claim: claim, kept_out: kept_out, comes_in: comes_in?}} <- said,
        {field, value} <- [
          {"claim", claim},
          {"shown", shown(%{choice: kept_out != nil, kept_out: kept_out})},
          {"in", if(comes_in?, do: "1", else: "0")}
        ],
        do: {"devices[#{node_id}][#{field}]", value}
  end

  @doc "What becomes of somebody's devices when they join."
  def becomes(%{devices: :not_ready}, org),
    do:
      "Each of your devices gets an address in it once #{org.name}'s network is ready. " <>
        "From then on you can keep a device out, on the device's own page."

  def becomes(%{devices: [_one | _more]}, _org),
    do:
      "The devices you leave ticked get an address in it, but for any that the organisation " <>
        "has taken out."

  def becomes(_none_or_not_said, _org),
    do:
      "Each of your devices gets an address in it, unless you keep it out or the organisation " <>
        "has taken it out."

  @doc "What to say of whether an owner lets devices in."
  def asks(%{asks: true}, org),
    do: "An owner of #{org.name} lets each new device in. Yours may wait for that."

  def asks(%{asks: :unknown, devices: devices}, org) when devices != :not_ready,
    do:
      "6net could not tell right now whether an owner of #{org.name} has to let your devices in."

  def asks(_joining, _org), do: nil

  @doc "What to say of a device there is no box for."
  def no_choice(%{kept_out: true}),
    do: "It has not finished joining 6net. You keep it out, and it stays out."

  def no_choice(_device),
    do:
      "It has not finished joining 6net, and comes in with you unless the organisation has " <>
        "taken it out. Once it has joined 6net, you can keep it out on its own page."

  @doc "The status, and what to tell somebody who has not joined for want of what they chose."
  def not_joined(reason)
      when reason in [:devices_changed, :claim_changed, :being_removed, :not_joined_yet],
      do:
        {409,
         "You have not joined yet. Your devices have changed since you opened this page. " <>
           "Look at them again, and then join."}

  def not_joined(:another_org),
    do:
      {409,
       "You have not joined yet. You have opened another invitation since, and this is the " <>
         "page of that one."}

  def not_joined(_refused),
    do:
      {503,
       "You have not joined yet. 6net could not do what you chose for every device, or did not " <>
         "say whether it had. Try again in a moment. A device that is kept out already stays out."}
end
