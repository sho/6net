defmodule SixnetAccounts.Orgs.Inspection do
  @moduledoc """
  What is going on in an organisation's network, for the people in it: whether
  one device may reach another, which connections were refused, and what was
  done and by whom. It reads the control API and changes nothing.

  ## Who may ask

  Any member may ask about two devices: the policy that decides it is every
  member's to read. The refused connections and the activity are for owners.

  That is decided here, from this service's own rows, before anything is
  asked. The control API answers for a network as a whole and does not know an
  owner from a member, so what it says is never taken for leave to show it.

  ## What is passed on

  An answer is read field by field into what the pages show, and nothing else
  of it leaves this module. A word that is not known here is passed on as
  `nil`, and a row that cannot be read is left out. An answer that is not one
  at all is `{:error, :retry}`: no page says that a device may be reached, or
  that nothing was refused, because an answer could not be read.
  """

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Org

  @read_ms 10_000
  @page 50

  @type error :: :not_found | :forbidden | :org_not_ready | :not_ready | :retry
  @type device :: %{name: String.t() | nil, owner: String.t() | nil}

  ## May A reach B

  @type question :: %{
          from: Ecto.UUID.t(),
          to: Ecto.UUID.t(),
          port: 1..65_535,
          proto: String.t()
        }

  # What an answer gives as its reason, and as what allows it.
  @reasons %{
    "no_grant" => :no_grant,
    "port_not_declared" => :port_not_declared,
    "grant_expired" => :grant_expired,
    "claim_expired" => :claim_expired,
    "not_in_network" => :not_in_network,
    "network_closed" => :network_closed,
    "stale_filter" => :stale_filter
  }
  @bases %{"acl_policy" => :policy, "same_owner" => :same_owner, "explicit" => :opened}

  @doc """
  Reads a question off a form: two different devices of the organisation's, by
  their node ids, a port, and `tcp` or `udp`.

  The devices are those the organisation's page lists (`Orgs.devices/1`). An id
  that is not one of them is refused as any other is, whatever it may name.
  """
  @spec question([%{node_id: Ecto.UUID.t()}], map()) ::
          {:ok, question()}
          | {:error, :choose_devices | :same_device | :invalid_port | :invalid_proto}
  def question(devices, params) do
    ids = Enum.map(devices, & &1.node_id)
    [from, to] = [params["from"], params["to"]]

    cond do
      from not in ids or to not in ids -> {:error, :choose_devices}
      from == to -> {:error, :same_device}
      params["proto"] not in ["tcp", "udp"] -> {:error, :invalid_proto}
      true -> with {:ok, port} <- port(params["port"]), do: {:ok, asked(from, to, port, params)}
    end
  end

  defp asked(from, to, port, params),
    do: %{from: from, to: to, port: port, proto: params["proto"]}

  defp port(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _not_a_port -> {:error, :invalid_port}
    end
  end

  defp port(_other), do: {:error, :invalid_port}

  @doc """
  Whether one device may reach another now, and why. For any member. `why` is
  nil where the control API gave no reason that is known here.
  """
  @spec check(Account.t(), String.t(), question()) ::
          {:ok, %{allowed: boolean(), why: atom() | nil}} | {:error, error()}
  def check(%Account{} = account, slug, %{} = question) do
    with {:ok, org, _role} <- Orgs.for_member(account, slug),
         :ok <- ready(org),
         {:ok, body} <- ask(account, org, "/check", question) do
      case body do
        %{"allowed" => true} -> {:ok, %{allowed: true, why: word(@bases, body["basis"])}}
        %{"allowed" => false} -> {:ok, %{allowed: false, why: word(@reasons, body["reason"])}}
        _unread -> {:error, :retry}
      end
    end
  end

  ## Refused connections

  @type refusal :: %{
          from: device(),
          to: device(),
          port: pos_integer(),
          count: pos_integer(),
          first_seen_at: DateTime.t(),
          last_seen_at: DateTime.t(),
          why: atom() | nil
        }

  @doc """
  The connections the network refused lately, newest first. For owners. Only
  to read: nothing is allowed or put away from here.
  """
  @spec refusals(Account.t(), String.t()) :: {:ok, Org.t(), [refusal()]} | {:error, error()}
  def refusals(%Account{} = account, slug) do
    with {:ok, org} <- owned(account, slug),
         {:ok, body} <- ask(account, org, "/refusals"),
         {:ok, rows} <- rows(body, "refusals") do
      known = known(org)
      {:ok, org, Enum.flat_map(rows, &refusal(&1, known))}
    end
  end

  defp refusal(row, known) do
    with %{"port" => port, "count" => count} when is_integer(port) and is_integer(count) <- row,
         {:ok, first} <- time(row["first_seen_at"]),
         {:ok, last} <- time(row["last_seen_at"]) do
      [
        %{
          from: device(known, row["source_node_id"], row["source"]),
          to: device(known, row["destination_node_id"], row["destination"]),
          port: port,
          count: count,
          first_seen_at: first,
          last_seen_at: last,
          why: word(@reasons, row["reason"])
        }
      ]
    else
      _unread -> []
    end
  end

  ## Activity

  @type event :: %{
          what: {ledger :: String.t(), type :: String.t()},
          device: String.t() | nil,
          at: DateTime.t(),
          by: String.t() | nil
        }

  @doc """
  What was done in the network and by whom, newest first, #{@page} at a time.
  For owners. `before` is a time as the last page gave it in `older`, and
  anything else is the first page. `older` is nil on the last page.

  `device` is what the device is called, where the control API says or this
  service knows, and nil where neither does. `by` is the person who did it, and
  nil for what 6net did itself, whoever its operators are.
  """
  @spec activity(Account.t(), String.t(), term()) ::
          {:ok, Org.t(), %{events: [event()], older: String.t() | nil}} | {:error, error()}
  def activity(%Account{} = account, slug, before \\ nil) do
    page =
      case time(before) do
        {:ok, _at} -> %{limit: @page, before: before}
        :error -> %{limit: @page}
      end

    with {:ok, org} <- owned(account, slug),
         {:ok, body} <- ask(account, org, "/timeline", page),
         {:ok, rows} <- rows(body, "events") do
      known = known(org)
      {:ok, org, %{events: Enum.flat_map(rows, &event(&1, known)), older: older(rows)}}
    end
  end

  # From what was sent and not from what could be read of it, so that a row
  # left out does not end the pages.
  defp older(rows) when length(rows) < @page, do: nil

  defp older(rows) do
    with %{"at" => at} <- List.last(rows), {:ok, _at} <- time(at), do: at, else: (_ -> nil)
  end

  defp event(row, known) do
    with %{"ledger" => ledger, "type" => type} when is_binary(ledger) and is_binary(type) <- row,
         {:ok, at} <- time(row["at"]) do
      [
        %{
          what: {ledger, type},
          device: about(row["subject"], known),
          at: at,
          by: by(row["actor"])
        }
      ]
    else
      _unread -> []
    end
  end

  # The name is the control API's, which has one for a device that has left.
  # Not every subject has a name or a `node_id`: that depends on what the
  # event is about, and on the control API's release.
  defp about(%{"kind" => "organization"}, _known), do: nil

  defp about(%{} = subject, known) do
    node_id = subject["node_id"] || (subject["kind"] == "node" && subject["id"])
    named(subject["name"]) || device(known, node_id, nil).name
  end

  defp about(_none, _known), do: nil

  defp by(%{"kind" => "user"} = actor), do: named(actor["display"]) || "Somebody"
  defp by(_ours), do: nil

  ## Asking

  defp owned(account, slug) do
    with {:ok, org, role} <- Orgs.for_member(account, slug),
         :ok <- if(role == :owner, do: :ok, else: {:error, :forbidden}),
         :ok <- ready(org),
         do: {:ok, org}
  end

  defp ready(%Org{prefix: nil}), do: {:error, :org_not_ready}
  defp ready(%Org{}), do: :ok

  defp ask(account, org, path, query \\ %{}) do
    query = if query == %{}, do: "", else: "?" <> URI.encode_query(query)

    call = %{
      method: :get,
      path: "/networks/#{org.id}#{path}#{query}",
      actor: Commands.actor(account)
    }

    case Client.call(call, timeout_ms: @read_ms) do
      {:ok, %Answer{status: 200, body: %{} = body}} -> {:ok, body}
      {:error, {:paused, _reason}} -> {:error, :not_ready}
      _no_answer_to_it -> {:error, :retry}
    end
  end

  ## Reading what was answered

  defp rows(body, key) do
    case body do
      %{^key => rows} when is_list(rows) -> {:ok, rows}
      _unread -> {:error, :retry}
    end
  end

  defp word(words, said), do: if(is_binary(said), do: words[said])

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> {:ok, at}
      {:error, _reason} -> :error
    end
  end

  defp time(_other), do: :error

  # The organisation's devices as its page lists them, by node id.
  defp known(org), do: Map.new(Orgs.devices(org), &{&1.node_id, &1})

  defp device(known, node_id, said) do
    case known do
      %{^node_id => device} -> %{name: named(device.name) || named(said), owner: device.owner}
      _unknown -> %{name: named(said), owner: nil}
    end
  end

  defp named(name) when is_binary(name) and name != "", do: name
  defp named(_none), do: nil
end
