defmodule Sixnet.Overlay.ServiceKinds.NameCheck do
  @moduledoc """
  Stops a release from serving while a tenant's kind bears a name the control
  plane defines (`Sixnet.Overlay.ServiceKinds`, "A name the control plane
  defines later").

  It is a child of the application, started straight after the repository and
  before anything that runs a job or takes a request. It asks one statement,
  `Sixnet.Overlay.ServiceKinds.clashes/0`, whether or not tenants may define
  kinds in this deployment, since definitions and their services outlive the
  setting.

    * **Answered at start, no clash.** It logs that once and is not started:
      there is nothing left for it to do.
    * **Answered at start, a clash.** It logs each tenant and word at `error`
      and refuses to start, and so the application does not start.
    * **The database cannot be asked.** The start goes on, as it does today
      with no database, and says so. The check keeps asking: after two
      seconds, then twice as long each time up to a minute. When it is
      answered it acts on the answer. No clash: it logs once and stops asking.
      A clash: it logs each tenant and word at `error` and stops the system
      with status 1, as a refused start would have.

  A database with no `service_kinds` table yet holds no definition, which is
  an answer: no clash.
  """

  use GenServer, restart: :transient

  require Logger

  alias Sixnet.Overlay.ServiceKinds

  @first_wait 2_000
  @longest_wait 60_000

  @doc """
  `opts` are for tests: `ask:` in place of
  `Sixnet.Overlay.ServiceKinds.clashes/0`, `stop:` in place of stopping the
  system, and `first_wait:` and `longest_wait:` in milliseconds.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    state = %{
      ask: Keyword.get(opts, :ask, &ServiceKinds.clashes/0),
      stop: Keyword.get(opts, :stop, fn -> System.stop(1) end),
      wait: Keyword.get(opts, :first_wait, @first_wait),
      longest_wait: Keyword.get(opts, :longest_wait, @longest_wait)
    }

    case state.ask.() do
      {:ok, []} ->
        clear()
        :ignore

      {:ok, clashes} ->
        report(clashes)
        {:stop, {:reserved_kind_names, clashes}}

      {:error, :unreachable} ->
        Logger.warning(
          "the database could not be asked whether a tenant's kind of service bears a name " <>
            "the control plane defines; starting, and asking again until it answers"
        )

        {:ok, again(state)}
    end
  end

  @impl true
  def handle_info(:ask, state) do
    case state.ask.() do
      {:ok, []} ->
        clear()
        {:stop, :normal, state}

      {:ok, clashes} ->
        report(clashes)
        Logger.error("stopping: a release does not serve while a kind's name is defined twice")
        state.stop.()
        {:stop, :normal, state}

      {:error, :unreachable} ->
        {:noreply, again(state)}
    end
  end

  defp again(%{wait: wait, longest_wait: longest} = state) do
    Process.send_after(self(), :ask, wait)
    %{state | wait: min(wait * 2, longest)}
  end

  defp clear,
    do: Logger.info("no tenant's kind of service bears a name the control plane defines")

  defp report(clashes), do: Enum.each(clashes, &Logger.error(ServiceKinds.describe(&1)))
end
