defmodule Sixnet.Overlay.RuntimeRevocation do
  @moduledoc """
  The runtime-removal entry point: commit a retry promise before attempting
  immediate revocation. Inside an owner transaction the job commits with its
  decision and the attempt runs only after the outermost commit.
  """
  require Logger
  alias Sixnet.Overlay.Revocation
  alias Sixnet.Overlay.RuntimeRevocationWorker
  alias Sixnet.AfterCommit

  def request(run) do
    with {:ok, job} <- RuntimeRevocationWorker.enqueue(run.id) do
      AfterCommit.run(fn ->
        case Revocation.revoke_runtime(run) do
          {:ok, _} ->
            :ok

          {:error, _reason} ->
            Logger.warning("Runtime revocation deferred to queued retry - runtime_id: #{run.id}")
        end
      end)

      {:ok, job}
    end
  end
end
