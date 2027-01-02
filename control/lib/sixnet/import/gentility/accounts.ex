defmodule Sixnet.Import.Gentility.Accounts do
  @moduledoc """
  Gentility's organizations, people, machines, computers and runs, as this
  service's networks, subjects and memberships.

  These are the records Gentility tells a running service about through its
  outbox, and each is mapped here as it is there:

    * an organization is a network, with its prefix and when it closed;
    * a user is a person, with a name and never an address. `users.email` is
      not selected;
    * a machine is a machine, removed when it was deleted;
    * a computer is one when it is a guest: a loop's, or an organization's own
      made for a purpose, with a machine. A person's computer is their own
      business and is left out, and counted;
    * a run is a runtime when the network's tables name it. The rest never
      had a node.

  Ids are `uuid` as Postgres sends them, sixteen bytes.
  """

  alias Sixnet.Import.Gentility.Scrub
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Prefix

  @ended ~w(revoked retired)
  @purposes [nil, "site_runtime"]

  @type t :: %{
          networks: [map()],
          subjects: [map()],
          memberships: [map()],
          people: %{String.t() => String.t()},
          source_counts: %{String.t() => non_neg_integer()},
          notes: [String.t()],
          problems: [String.t()]
        }

  @doc """
  Every record, before the platform's are left out or a tenant is written on
  any. `problems` are what makes the import impossible.
  """
  @spec load(Source.t()) :: t()
  def load(%Source{} = source) do
    organizations = organizations(source)
    users = users(source)
    machines = machines(source)
    {computers, personal, purposes} = computers(source)
    runs = runs(source)
    {memberships, set_aside, unowned} = memberships(source, organizations)

    subjects = Enum.concat([users, machines, computers, runs])

    %{
      networks: organizations,
      subjects: subjects,
      memberships: memberships,
      people: Map.new(users, &{Ecto.UUID.load!(&1.id), &1.label}),
      source_counts: %{
        "organizations" => length(organizations),
        "users" => length(users),
        "machines" => length(machines),
        "computers" => length(computers) + personal,
        "agent_runs (in the network)" => length(runs),
        "organization_memberships" => length(memberships) + set_aside + unowned
      },
      notes:
        counted([
          {personal, "computers are a person's own and are left out"},
          {set_aside, "earlier memberships are folded into the one that stands"},
          {unowned, "memberships name no person or no organization and are left out"}
        ]),
      problems:
        prefix_problems(source, organizations) ++
          slug_problems(organizations) ++
          purposes ++ duplicate_problems(subjects) ++ dangling(organizations, subjects)
    }
  end

  defp counted(counts), do: for({count, said} <- counts, count > 0, do: "#{count} #{said}")

  # Gentility has no approval of devices: every device was in, and a network
  # that is imported does not ask.
  defp organizations(source) do
    source
    |> Source.rows("""
    SELECT id, name, slug, overlay_prefix, closed_at, inserted_at, updated_at
    FROM public.organizations ORDER BY id
    """)
    |> Enum.map(fn [id, name, slug, prefix, closed_at, inserted_at, updated_at] ->
      %{
        id: id,
        name: Scrub.label(name) || slug,
        slug: slug,
        overlay_prefix: rehomed(prefix),
        closed_at: closed_at,
        device_approval: false,
        tenant_id: nil,
        inserted_at: inserted_at,
        updated_at: updated_at
      }
    end)
  end

  # Gentility gave an organization a whole /64. Here it holds the first /80 of
  # that /64, in which every address it issued still is.
  defp rehomed(%Postgrex.INET{} = prefix) do
    case Prefix.legacy(prefix) do
      {:ok, here, _index} -> here
      {:error, :not_a_legacy_prefix} -> prefix
    end
  end

  defp rehomed(nil), do: nil

  defp users(source) do
    source
    |> Source.rows("""
    SELECT id, first_name, last_name, inserted_at, updated_at FROM public.users ORDER BY id
    """)
    |> Enum.map(fn [id, first, last, inserted_at, updated_at] ->
      subject(id, "user", nil, inserted_at, updated_at, %{
        label: Scrub.person_label(Ecto.UUID.load!(id), first, last)
      })
    end)
  end

  defp machines(source) do
    source
    |> Source.rows("""
    SELECT id, organization_id, slug, deleted_at, computer_id, inserted_at, updated_at
    FROM public.machines ORDER BY id
    """)
    |> Enum.map(fn [id, org, slug, deleted_at, computer, inserted_at, updated_at] ->
      subject(id, "machine", org, inserted_at, updated_at, %{
        label: slug,
        removed_at: deleted_at,
        computer_id: computer
      })
    end)
  end

  # `updated_at` is the closest the row has to when the computer ended, and an
  # ended computer is not written again.
  defp computers(source) do
    {guests, personal} =
      source
      |> Source.rows("""
      SELECT id, owner_organization_id, provider_instance, purpose, status, inserted_at, updated_at,
             org_machine_id IS NOT NULL AND owner_organization_id IS NOT NULL
               AND (owner_looper_id IS NOT NULL OR purpose IS NOT NULL)
      FROM public.computers ORDER BY id
      """)
      |> Enum.split_with(&List.last/1)

    subjects =
      Enum.map(guests, fn [id, org, runner, purpose, status, inserted_at, updated_at, _guest] ->
        subject(id, "computer", org, inserted_at, updated_at, %{
          label: "computer-#{Ecto.UUID.load!(id)}",
          runner: runner,
          purpose: purpose,
          removed_at: if(status in @ended, do: updated_at)
        })
      end)

    unknown = subjects |> Enum.map(& &1.purpose) |> Enum.uniq() |> Kernel.--(@purposes)

    {subjects, length(personal),
     Enum.map(
       unknown,
       &"computers.purpose has a value this service does not know: #{inspect(&1)}"
     )}
  end

  defp runs(source) do
    source
    |> Source.rows("""
    SELECT id, organization_id, sprite_name, inserted_at, updated_at FROM public.agent_runs
    WHERE id IN (
      SELECT case_runtime_id FROM public.nodes
      UNION SELECT case_runtime_id FROM public.enrollments
      UNION SELECT case_runtime_id FROM public.runtime_tokens
      UNION SELECT case_runtime_id FROM public.egress_facts)
    ORDER BY id
    """)
    |> Enum.map(fn [id, org, name, inserted_at, updated_at] ->
      subject(id, "runtime", org, inserted_at, updated_at, %{label: Scrub.label(name)})
    end)
  end

  defp subject(id, kind, org, inserted_at, updated_at, fields) do
    Map.merge(
      %{
        id: id,
        kind: kind,
        label: nil,
        handle: nil,
        organization_id: org,
        removed_at: nil,
        computer_id: nil,
        runner: nil,
        purpose: nil,
        tenant_id: nil,
        inserted_at: precise(inserted_at),
        updated_at: precise(updated_at)
      },
      fields
    )
  end

  # Users' times are whole seconds there and microseconds here.
  defp precise(%NaiveDateTime{microsecond: {part, _digits}} = at),
    do: %{at | microsecond: {part, 6}}

  # Gentility keeps a row for every time a person joined, and only the live one
  # is unique. Here there is one row for a person and a network. The live one
  # stands; else the one the organization's close ended, whose `ended_at` is
  # what a reopen looks for; else the last to end.
  defp memberships(source, organizations) do
    closed = Map.new(organizations, &{&1.id, &1.closed_at})

    {owned, unowned} =
      source
      |> Source.rows("""
      SELECT id, user_id, organization_id, deleted_at, inserted_at, updated_at
      FROM public.organization_memberships ORDER BY inserted_at, id
      """)
      |> Enum.split_with(fn [_id, user, org | _rest] -> user && org end)

    standing =
      owned
      |> Enum.group_by(fn [_id, user, org | _rest] -> {user, org} end)
      |> Enum.map(fn {{_user, org}, rows} ->
        [id, user, org, ended_at, inserted_at, updated_at] =
          Enum.max_by(rows, fn [_id, _user, _org, ended_at | _rest] ->
            {is_nil(ended_at), not is_nil(ended_at) and ended_at == closed[org],
             sortable(ended_at)}
          end)

        %{
          id: id,
          user_id: user,
          organization_id: org,
          ended_at: ended_at,
          inserted_at: inserted_at,
          updated_at: updated_at
        }
      end)

    {standing, length(owned) - length(standing), length(unowned)}
  end

  defp sortable(nil), do: 0
  defp sortable(at), do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)

  # A prefix with no slot naming it makes every later allocation fail, and one
  # whose slot names another organization would be handed out twice.
  defp prefix_problems(source, organizations) do
    slots =
      source
      |> Source.rows("SELECT index, organization_id FROM public.overlay_prefixes")
      |> Map.new(fn [index, organization] -> {Prefix.legacy_index(index), organization} end)

    prefixes = for %{overlay_prefix: prefix} = org <- organizations, prefix, do: {org, prefix}

    misread =
      for {org, prefix} <- prefixes, problem = misread(org, prefix, slots), do: problem

    shared =
      prefixes
      |> Enum.frequencies_by(&elem(&1, 1))
      |> Enum.count(fn {_prefix, held} -> held > 1 end)

    held = MapSet.new(prefixes, fn {org, _prefix} -> org.id end)
    stray = Enum.count(slots, fn {_index, org} -> org && not MapSet.member?(held, org) end)

    misread ++
      counted([
        {shared, "prefixes are held by more than one organization"},
        {stray, "rows of overlay_prefixes name an organization that has no prefix"}
      ])
  end

  defp misread(org, prefix, slots) do
    case Prefix.index_of(prefix) do
      {:ok, index} ->
        cond do
          Prefix.reserved?(index) ->
            "organization #{Ecto.UUID.load!(org.id)} has a reserved prefix"

          index > Prefix.max_index() ->
            "organization #{Ecto.UUID.load!(org.id)} has a prefix past the last one " <>
              "overlay_prefixes can hold"

          slots[index] != org.id ->
            "organization #{Ecto.UUID.load!(org.id)} has a prefix that overlay_prefixes does " <>
              "not give it"

          true ->
            nil
        end

      {:error, :not_an_org_prefix} ->
        "organization #{Ecto.UUID.load!(org.id)} has a prefix outside 6net's range"
    end
  end

  # By id: a slug is not repeated in what the import says.
  defp slug_problems(organizations) do
    for %{id: id, slug: slug} <- organizations, not Network.one_label?(slug) do
      "organization #{Ecto.UUID.load!(id)} has a slug that is not one DNS label: it is empty, " <>
        "has a dot, or is longer than 63 bytes"
    end
  end

  defp duplicate_problems(subjects) do
    subjects
    |> Enum.frequencies_by(& &1.id)
    |> Enum.count(fn {_id, held} -> held > 1 end)
    |> then(&counted([{&1, "ids are used by more than one person, machine, computer or run"}]))
  end

  defp dangling(organizations, subjects) do
    known = MapSet.new(organizations, & &1.id)

    subjects
    |> Enum.filter(&(&1.organization_id && not MapSet.member?(known, &1.organization_id)))
    |> Enum.frequencies_by(& &1.kind)
    |> Enum.map(fn {kind, count} ->
      "#{count} #{kind}s are in an organization that is not there"
    end)
  end
end
