defmodule Sixnet.Overlay.EgressRefusals do
  @moduledoc """
  What an organization's agents reached for and the relay refused — read off
  the egress facts so an allowlist can be grown from what agents actually
  need, rather than written up front.

  `Sixnet.Overlay.Egress.admit/2` writes every decision as a fact before it
  answers, refusals included, each with the host, the runtime and a reason. This groups the last day's `not_allowlisted` refusals by host, most
  tried first, and counts every other reason apart: a `no_reach_grant` or
  `runtime_ended` refusal is not one allowing the host would cure, so it is a
  number on the page and not a control.

  Bounded to a window because the facts are append-only and a chatty agent can
  write thousands; all-time would be a different question.
  """

  import Ecto.Query

  alias Sixnet.Overlay.EgressFact
  alias Sixnet.Repo

  @window_hours 24
  @allowlist_reason "not_allowlisted"

  @type host_row :: %{
          host: String.t(),
          count: pos_integer(),
          last_at: DateTime.t()
        }

  @type t :: %{
          hosts: [host_row()],
          other: %{String.t() => pos_integer()},
          window_hours: pos_integer()
        }

  @doc "The window, in hours, the read covers."
  @spec window_hours() :: pos_integer()
  def window_hours, do: @window_hours

  @doc """
  The last day's refusals for one organization: `hosts` the allowlist turned
  away, grouped and ordered by how often; `other` counts by reason for the
  refusals allowing a host would not cure.

  `since:` narrows the window; the default is the last `window_hours/0`.
  """
  @spec recent(Ecto.UUID.t(), keyword()) :: t()
  def recent(org_id, opts \\ []) do
    since =
      Keyword.get_lazy(opts, :since, fn ->
        DateTime.add(DateTime.utc_now(), -@window_hours, :hour)
      end)

    %{
      hosts: hosts(org_id, since),
      other: other(org_id, since),
      window_hours: @window_hours
    }
  end

  defp hosts(org_id, since) do
    refused(org_id, since)
    |> where([f], f.reason == @allowlist_reason)
    |> group_by([f], f.host)
    |> select([f], %{host: f.host, count: count(f.id), last_at: max(f.inserted_at)})
    |> order_by([f], desc: count(f.id), desc: max(f.inserted_at))
    |> Repo.all()
  end

  defp other(org_id, since) do
    refused(org_id, since)
    |> where([f], f.reason != @allowlist_reason)
    |> group_by([f], f.reason)
    |> select([f], {f.reason, count(f.id)})
    |> Repo.all()
    |> Map.new()
  end

  defp refused(org_id, since) do
    EgressFact
    |> where([f], f.organization_id == ^org_id and f.kind == :admit and f.decision == :refuse)
    |> where([f], f.inserted_at >= ^since)
  end
end
