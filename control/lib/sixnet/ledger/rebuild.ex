defmodule Sixnet.Ledger.Rebuild do
  @moduledoc """
  Rewrites a ledger's projections from its own events, for an operator.

  `Sixnet.Ledger.rebuild/3` is the mechanism; this is the command around
  it — resolve a registry key and an organization, list the subjects, run
  them, report what happened. `mix ledger.rebuild` is its front door in development.

  A ledger whose spec has no `rebuild:` cannot be rebuilt and says so: a
  projection promises to handle the rows one append inserted, which is not the
  same job.

  ## `dry_run: true` writes nothing

  It replays each subject's stream through the spec's reducer and prints the
  state the stream says the projection should be in. It reads the SAME stream
  the real rebuild would — narrowed to the organization — because
  a subject id is not promised unique across organizations, and an unscoped
  preview could fold two organizations' events together and disagree with the rebuild it is
  previewing.

  It does NOT print the projection row beside it: a spec names its EVENT
  schema, and the row the events project onto belongs to the owner, which this has no general way to fetch.
  Compare by eye against the record, or trust the ledger's parity test, which
  does the comparison properly for the fields the stream owns.

  ## Run it on a quiet subject

  Both advisory locks are taken with `pg_try_advisory_xact_lock`, so a subject
  with a writer in flight is reported `:busy` and skipped rather than queued
  behind. That is deliberate: a rebuild that waits can be the one Postgres
  kills when its lock order crosses a live writer's.
  """

  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger
  alias Sixnet.Ledger.Registry
  alias Sixnet.Ledger.Spec
  alias Sixnet.Repo

  # One subject is one transaction, and a long stream is
  # thousands of rows: well past the pool's 15s default. An operator's run on a
  # quiet subject can afford to wait.
  @timeout :timer.minutes(10)

  @type tally :: %{rebuilt: non_neg_integer(), failed: [{term(), term()}]}

  @type error ::
          :ledger_required
          | :organization_required
          | {:unknown_ledger, String.t()}
          | {:unknown_organization, String.t()}
          | {:subject_not_in_organization, String.t(), String.t()}
          | {:malformed_subject, String.t(), [atom()]}

  @doc """
  Rebuilds one subject, or every subject in an organization.

  Options:

    * `:ledger` — a `Sixnet.Ledger.Registry` key, as a string or an atom.
      Required
    * `:org` — an organization's slug or id. Required
    * `:subject` — one subject. A multi-column subject is written `kind:id`,
      in the spec's column order. Without it, every subject in the
      organization
    * `:dry_run` — replay and print, write nothing
    * `:puts` / `:alert` — where the lines go. Default `IO.puts/1`
  """
  @spec run(keyword()) :: {:ok, tally() | :dry_run} | {:error, error()}
  def run(opts \\ []) do
    puts = Keyword.get(opts, :puts, &IO.puts/1)
    alert = Keyword.get(opts, :alert, puts)

    with {:ok, {key, owner, spec}} <- fetch_ledger(Keyword.get(opts, :ledger)),
         {:ok, organization} <- fetch_organization(Keyword.get(opts, :org)),
         {:ok, subjects} <- subjects(spec, organization, Keyword.get(opts, :subject)) do
      puts.(
        "#{key} (#{inspect(owner)}, #{Spec.table(spec)}) — " <>
          "#{length(subjects)} subject(s) in #{organization.slug}"
      )

      cond do
        Keyword.get(opts, :dry_run, false) ->
          dry_run(spec, organization, subjects, puts)

        Keyword.get(opts, :subject) ->
          {:ok, report(rebuild_subjects(spec, organization, subjects), puts, alert)}

        true ->
          {:ok, report(Ledger.rebuild_org(spec, organization.id, timeout: @timeout), puts, alert)}
      end
    end
  end

  @doc "An error from `run/1`, as a line an operator can act on."
  @spec message(error()) :: String.t()
  def message(:ledger_required), do: "a ledger is required. #{registered()}"
  def message(:organization_required), do: "an organization is required"

  def message({:unknown_ledger, key}), do: "no ledger #{key}. #{registered()}"

  def message({:unknown_organization, slug_or_id}), do: "no organization #{slug_or_id}"

  def message({:subject_not_in_organization, subject, slug}),
    do: "subject #{subject} has no events in #{slug}"

  def message({:malformed_subject, table, fields}) do
    "#{table} identifies a subject by #{Enum.map_join(fields, ":", &to_string/1)} — " <>
      "write it #{Enum.map_join(fields, ":", &"<#{&1}>")}"
  end

  defp registered,
    do: "Registered: " <> Enum.map_join(Registry.keys(), ", ", &to_string/1)

  defp fetch_ledger(nil), do: {:error, :ledger_required}
  defp fetch_ledger(key) when is_atom(key), do: fetch_ledger(Atom.to_string(key))

  defp fetch_ledger(key) when is_binary(key) do
    case Enum.find(Registry.all(), fn {entry, _owner, _spec} -> to_string(entry) == key end) do
      nil -> {:error, {:unknown_ledger, key}}
      entry -> {:ok, entry}
    end
  end

  defp fetch_organization(nil), do: {:error, :organization_required}

  defp fetch_organization(slug_or_id) do
    # `Ecto.UUID.cast/1` also accepts a RAW 16-byte uuid, so every
    # sixteen-character slug casts. One that does is tried as either.
    organization =
      case Ecto.UUID.cast(slug_or_id) do
        {:ok, id} -> Repo.get(Network, id) || Repo.get_by(Network, slug: slug_or_id)
        :error -> Repo.get_by(Network, slug: slug_or_id)
      end

    if organization, do: {:ok, organization}, else: {:error, {:unknown_organization, slug_or_id}}
  end

  defp subjects(spec, organization, nil), do: {:ok, Ledger.subjects(spec, organization.id)}

  defp subjects(spec, organization, subject) do
    with {:ok, parsed} <- parse_subject(spec, subject) do
      # The organization picks the org lock and names the org in the output; a
      # subject from another org would rebuild under the wrong lock and report
      # under the wrong name. The subject must be one this org's stream
      # actually contains.
      if parsed in Ledger.subjects(spec, organization.id) do
        {:ok, [parsed]}
      else
        {:error, {:subject_not_in_organization, format_subject(parsed), organization.slug}}
      end
    end
  end

  # A multi-column subject is written `kind:id`, in the spec's column order —
  # `document:0199…` for a memory subject. Its columns are strings and its ids
  # are UUIDs, neither of which contains a colon.
  defp parse_subject(spec, subject) do
    case Spec.subject_fields(spec) do
      [_one] ->
        {:ok, subject}

      fields ->
        values = String.split(subject, ":")

        if length(values) == length(fields) do
          {:ok, List.to_tuple(values)}
        else
          {:error, {:malformed_subject, Spec.table(spec), fields}}
        end
    end
  end

  defp dry_run(%Spec{reducer: nil}, _organization, _subjects, puts) do
    puts.("  this ledger has no reducer: there is nothing to replay. Nothing written.")

    {:ok, :dry_run}
  end

  defp dry_run(spec, organization, subjects, puts) do
    for subject <- subjects do
      puts.(
        "  #{format_subject(subject)}  #{inspect(replay_in_org(spec, organization, subject))}"
      )
    end

    puts.(
      "\n  Replayed state only — the projection row it would be written to " <>
        "belongs to the ledger's owner, not to its event schema. Nothing written."
    )

    {:ok, :dry_run}
  end

  # `Ledger.replay/3` folds a subject's stream across every organization that
  # has one, which is right for a ledger whose subject id is a primary key and
  # wrong for one whose subject column has no foreign key behind it. `Ledger.rebuild/3` scopes its own read by `:organization_id`
  # and a preview that did not would be a preview of a different fold — the
  # wrong tenant's final status, or a raise on a stream the rebuild would
  # never have seen. Same read, same answer.
  defp replay_in_org(spec, organization, subject) do
    case Ledger.stream(spec, subject, Repo, organization_id: organization.id) do
      [] -> :empty_stream
      stream -> spec.reducer.reduce(stream)
    end
  end

  # One named subject rebuilds on its own; a whole organization goes through
  # `Ledger.rebuild_org/3`, which walks the subjects it finds and reports each
  # one's failure against that subject.
  defp rebuild_subjects(spec, organization, subjects) do
    Enum.reduce(subjects, %{rebuilt: 0, failed: []}, fn subject, tally ->
      case Ledger.rebuild(spec, subject, organization_id: organization.id, timeout: @timeout) do
        {:ok, _state} -> %{tally | rebuilt: tally.rebuilt + 1}
        {:error, reason} -> %{tally | failed: [{subject, reason} | tally.failed]}
      end
    end)
    |> Map.update!(:failed, &Enum.reverse/1)
  end

  defp report(%{rebuilt: rebuilt, failed: failed} = tally, puts, alert) do
    for {subject, reason} <- failed do
      alert.("  #{format_subject(subject)}  #{inspect(reason)}")
    end

    puts.("\n  #{rebuilt} rebuilt, #{length(failed)} failed")

    tally
  end

  defp format_subject(subject) when is_tuple(subject),
    do: subject |> Tuple.to_list() |> Enum.join(":")

  defp format_subject(subject), do: to_string(subject)
end
