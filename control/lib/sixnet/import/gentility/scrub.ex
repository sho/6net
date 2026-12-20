defmodule Sixnet.Import.Gentility.Scrub do
  @moduledoc """
  Keeps addresses and people's other details out of what is copied.

  6net holds no email address. Gentility keeps them in `users`, which the
  import never selects, and two other places can carry one: text somebody
  typed, and the actor beside each event, which Gentility stores as a snapshot
  of its whole principal.
  """

  @address ~r/[^\s@"'<>()\[\],;:]+@[^\s@"'<>()\[\],;:]+\.[^\s@"'<>()\[\],;:.]{2,}/u
  @blank "[address removed]"

  @doc """
  What a person is called here: their name, or a label made from their id when
  they have none. Some sign-in providers send the address as the name, which is
  no name here. Gentility says the same of a person it tells this service about
  (`Gentility.Overlay.Mirror.person_label/1`), so the two agree.
  """
  @spec person_label(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def person_label(id, first_name, last_name) do
    name = [first_name, last_name] |> Enum.reject(&is_nil/1) |> Enum.join(" ") |> String.trim()

    if name == "" or name =~ "@",
      do: "person-#{String.slice(id, -8, 8)}",
      else: String.slice(name, 0, 255)
  end

  @doc "A label somebody chose, or nil for one that could be an address."
  @spec label(String.t() | nil) :: String.t() | nil
  def label(nil), do: nil
  def label(label), do: if(label =~ "@", do: nil, else: label)

  @doc "The value with every address in it blanked, at any depth."
  @spec redact(term()) :: term()
  def redact(value) when is_binary(value) do
    if address?(value), do: Regex.replace(@address, value, @blank), else: value
  end

  def redact(value) when is_list(value), do: Enum.map(value, &redact/1)

  def redact(value) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, held} -> {redact(key), redact(held)} end)

  def redact(value), do: value

  @doc "Whether the value holds an address, at any depth."
  @spec address?(term()) :: boolean()
  def address?(value) when is_binary(value) do
    # A uuid or an encrypted value is a binary too, and not text.
    :binary.match(value, "@") != :nomatch and String.valid?(value) and
      Regex.match?(@address, value)
  end

  def address?(value) when is_list(value), do: Enum.any?(value, &address?/1)

  def address?(value) when is_map(value) and not is_struct(value),
    do: Enum.any?(value, fn {key, held} -> address?(key) or address?(held) end)

  def address?(_value), do: false

  @doc """
  An event's actor in this service's shape (`Sixnet.Actor.to_map/1`), from the
  kind and id columns beside it and Gentility's principal.

  Only the kind, the id and a name to show are carried. The principal also
  holds who was impersonating whom, API key ids and outside logins, which are
  Gentility's to keep.
  """
  @spec actor(map() | nil, String.t() | nil, String.t() | nil, %{String.t() => String.t()}) ::
          map() | nil
  def actor(nil, _kind, _id, _people), do: nil

  def actor(stored, kind, id, people) when is_map(stored) do
    principal = if is_map(stored["principal"]), do: stored["principal"], else: %{}
    kind = redact(kind || principal["kind"])

    %{"kind" => kind, "id" => redact(id), "display" => display(principal, people) || kind}
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp display(principal, people) do
    people[principal["user_id"]] || people[principal["admin_user_id"]] ||
      named(principal["agent"], "name") || named(principal["desk_host"], "label")
  end

  defp named(%{} = held, key) do
    case held[key] do
      name when is_binary(name) -> label(name)
      _none -> nil
    end
  end

  defp named(_absent, _key), do: nil
end
