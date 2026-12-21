defmodule SixnetAccountsWeb.UI do
  @moduledoc """
  Small pieces of markup the pages share: the 6net mark, icons, copy buttons
  and the tone of a status. The look is all in `priv/static/app.css`; nothing
  here writes a `style` attribute, so the pages keep to the content security
  policy.
  """

  import Phoenix.HTML, only: [html_escape: 1, safe_to_string: 1]

  @svg ~s(viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" ) <>
         ~s(stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false")

  @icons %{
    copy:
      ~s(<rect x="8.5" y="8.5" width="11" height="11" rx="2"/>) <>
        ~s(<path d="M15.5 8.5V6A1.5 1.5 0 0 0 14 4.5H6A1.5 1.5 0 0 0 4.5 6v8A1.5 1.5 0 0 0 6 15.5h2.5"/>),
    check: ~s(<path d="m5 12.5 4.5 4.5L19 7.5"/>),
    back: ~s(<path d="M19 12H5m6-6-6 6 6 6"/>),
    arrow: ~s(<path d="m9 6 6 6-6 6"/>),
    passkey:
      ~s(<circle cx="9" cy="8" r="3.5"/><path d="M3 20v-.5A6 6 0 0 1 12.5 14"/>) <>
        ~s(<circle cx="17.5" cy="13.5" r="2.5"/><path d="M17.5 16v5m0-2h2"/>),
    mail: ~s(<rect x="3" y="5" width="18" height="14" rx="2"/><path d="m3.5 6.5 8.5 6 8.5-6"/>),
    terminal:
      ~s(<rect x="3" y="4.5" width="18" height="15" rx="2"/><path d="m7 9.5 3 2.5-3 2.5M12.5 15H17"/>),
    device: ~s(<rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8M12 16v4"/>),
    shield: ~s(<path d="M12 3 4.5 6v5.5c0 4.5 3.2 8.2 7.5 9.5 4.3-1.3 7.5-5 7.5-9.5V6Z"/>),
    link:
      ~s(<path d="M10 14a4 4 0 0 0 5.66 0l3-3a4 4 0 0 0-5.66-5.66l-1 1"/>) <>
        ~s(<path d="M14 10a4 4 0 0 0-5.66 0l-3 3a4 4 0 0 0 5.66 5.66l1-1"/>),
    plus: ~s(<path d="M12 5v14M5 12h14"/>),
    users:
      ~s(<circle cx="9" cy="8.5" r="3.5"/><path d="M2.5 20a6.5 6.5 0 0 1 13 0"/>) <>
        ~s(<path d="M16 5.2a3.5 3.5 0 0 1 0 6.6M18.5 14.5a6.5 6.5 0 0 1 3 5.5"/>),
    alert: ~s(<path d="M12 3.5 2.5 20h19Z"/><path d="M12 10v4.5M12 17.5h.01"/>),
    info: ~s(<circle cx="12" cy="12" r="9"/><path d="M12 11v5.5M12 7.5h.01"/>),
    share:
      ~s(<circle cx="6" cy="12" r="2.5"/><circle cx="18" cy="6" r="2.5"/><circle cx="18" cy="18" r="2.5"/><path d="m8.2 10.8 7.6-3.6M8.2 13.2l7.6 3.6"/>),
    tag:
      ~s(<path d="M3.5 12.6V4.5a1 1 0 0 1 1-1h8.1l8 8a1 1 0 0 1 0 1.4l-7.7 7.7a1 1 0 0 1-1.4 0Z"/><circle cx="8" cy="8" r="1.25"/>)
  }

  # The Octicons GitHub mark (MIT), filled rather than stroked.
  @github ~s(<svg class="icon" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" focusable="false">) <>
            ~s(<path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8Z"/></svg>)

  @doc "The 6net mark: a hexagonal node with its three links and an ember core."
  def mark(class \\ "mark") do
    {:safe,
     ~s(<svg class="#{escape(class)}" viewBox="0 0 24 24" fill="none" aria-hidden="true" focusable="false">) <>
       ~s(<path class="mark-hex" d="M12 2.5 20.25 7.25v9.5L12 21.5 3.75 16.75v-9.5Z"/>) <>
       ~s(<path class="mark-mesh" d="M12 12V2.5M12 12l8.25 4.75M12 12l-8.25 4.75"/>) <>
       ~s(<circle class="mark-core" cx="12" cy="12" r="2.75"/></svg>)}
  end

  @doc "An inline icon by name. It is decoration: say what it means in text."
  def icon(:github), do: {:safe, @github}

  def icon(name) when is_map_key(@icons, name),
    do: {:safe, ~s(<svg class="icon" #{@svg}>) <> Map.fetch!(@icons, name) <> "</svg>"}

  @doc """
  A button that copies `value`, hidden until `ui.js` shows it. `label` says
  what it copies, for people who cannot see the button's icon.
  """
  def copy_button(value, label \\ "Copy") do
    copy(~s(data-copy="#{escape(value)}"), label)
  end

  @doc "A button that copies the text of the element with id `id`."
  def copy_from(id, label \\ "Copy"), do: copy(~s(data-copy-from="#{escape(id)}"), label)

  defp copy(attribute, label) do
    {:safe,
     ~s(<button type="button" class="copy" #{attribute} aria-label="#{escape(label)}" hidden>) <>
       safe_to_string(icon(:copy)) <>
       safe_to_string(icon(:check)) <>
       ~s(<span class="copy-text">Copy</span></button>)}
  end

  defp escape(value), do: value |> to_string() |> html_escape() |> safe_to_string()

  @doc "The tone of an organisation's network status, for its dot."
  def tone(:in_force), do: "ok"
  def tone(:none), do: "ok"
  def tone(:taking_effect), do: "pending"
  def tone(:held), do: "pending"
  def tone(:no_room), do: "warn"
  def tone(_status), do: "idle"

  @doc "A short name for a network status, for a badge beside the long one."
  def short(:in_force), do: "Active"
  def short(:none), do: "Ready"
  def short(:taking_effect), do: "Taking effect"
  def short(:held), do: "Held"
  def short(:no_room), do: "Waiting"
  def short(_status), do: "Unknown"

  @doc "The tone of a cross-organisation link's status."
  def link_tone("active"), do: "ok"
  def link_tone(status) when status in ["pending", "offered"], do: "pending"
  def link_tone(status) when status in ["revoked", "rejected", "closed"], do: "bad"
  def link_tone(_status), do: "idle"

  @doc "The first letter of a name, for its avatar."
  def initial(nil), do: "?"

  def initial(label) do
    case label |> to_string() |> String.trim() |> String.first() do
      nil -> "?"
      letter -> String.upcase(letter)
    end
  end
end
