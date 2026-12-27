defmodule SixnetAccountsWeb.HomeHTML do
  use SixnetAccountsWeb, :html

  embed_templates "home_html/*"

  def status(:none),
    do: "Ready for your first device. Its addresses are set aside when one joins."

  def status(:in_force), do: "Active."
  def status(:taking_effect), do: "Saved, taking effect."
  def status(:no_room), do: "Waiting: there is no room for a new network at the moment."
  def status(:held), do: "Saved, not in effect yet."

  def seen(nil), do: "not seen lately"

  def seen(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> "last seen " <> Calendar.strftime(at, "%-d %B %Y, %H:%M UTC")
      _other -> "not seen lately"
    end
  end

  @doc """
  When a device's sign-in lapses, or that it has, and nothing for one whose
  sign-in never does.
  """
  def sign_in(%{sign_in_expires_at: nil}), do: nil

  def sign_in(%{expired: true}),
    do: "Sign-in expired. Run 6net login on this device to bring it back."

  def sign_in(%{sign_in_expires_at: at}),
    do: "Signed in until " <> Calendar.strftime(at, "%-d %B %Y")

  @doc "The tone of a device's dot: seen in the last quarter of an hour, or not."
  def seen_tone(%{removing: true}), do: "warn"
  def seen_tone(%{needs_attention: true}), do: "warn"

  def seen_tone(%{last_seen_at: at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} ->
        if DateTime.diff(DateTime.utc_now(), at) < 15 * 60, do: "ok", else: "idle"

      _other ->
        "idle"
    end
  end

  def seen_tone(_device), do: "idle"
end
