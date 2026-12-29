defmodule Mix.Tasks.Ledger.Rebuild do
  @moduledoc """
  Rewrites a ledger's projections from its own events.

      mix ledger.rebuild --ledger overlay_nodes --org acme --dry-run
      mix ledger.rebuild --ledger overlay_nodes --org acme
      mix ledger.rebuild --ledger test_counters --org acme --subject 0199...

  `--ledger` is a key from `Sixnet.Ledger.Registry` — run the task with a
  key that does not exist and it lists the ones that do. `--org` is an
  organization's slug or its id. Without `--subject` every subject in the
  organization is rebuilt, under the org's advisory lock.

  `Sixnet.Ledger.Rebuild` is the whole of it: what `--dry-run` reads, why a
  ledger without a `rebuild:` refuses, and why a busy subject is skipped
  rather than queued. A release has no Mix and no command of its own for this:
  the same body is `Sixnet.Ledger.Rebuild.run/1`, which takes these switches as
  options and needs `Sixnet.Repo` started.
  """

  use Mix.Task

  alias Sixnet.Ledger.Rebuild

  @shortdoc "Rebuild one ledger's projections from its stream"

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        switches: [ledger: :string, org: :string, subject: :string, dry_run: :boolean]
      )

    Mix.Task.run("app.start")

    shell = Mix.shell()

    opts
    |> Keyword.merge(puts: &shell.info/1, alert: &shell.error/1)
    |> Rebuild.run()
    |> case do
      {:ok, result} -> result
      # Flags are this front door's vocabulary; the two "required" refusals
      # name the switch the operator actually types.
      {:error, :ledger_required} -> Mix.raise("--ledger is required")
      {:error, :organization_required} -> Mix.raise("--org is required")
      {:error, reason} -> Mix.raise(Rebuild.message(reason))
    end
  end
end
