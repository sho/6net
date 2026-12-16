defmodule SixnetAccounts.Control.Anchor do
  @moduledoc """
  Notices that the control API's events are not the ones we read.

  The last event read is kept whole. The one at the same position must still
  be that one: after a restore it is another event, or the position does not
  exist and the answer is 410. Either pauses the service. Both can also mean
  that the credential is another tenant's, so the reason does not say which.

  Until an event has been read there is nothing to compare, and no call is
  made. The consumer that reads events keeps each page's last one with
  `keep/1`, in the transaction that deals with the page, and checks before
  each poll.
  """

  import Ecto.Query

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Repo

  @compared ["position", "record_id", "occurred_at"]

  @doc "Keeps an event as the last one read, and its position as the cursor."
  @spec keep(map()) :: :ok
  def keep(%{"position" => position} = event) when is_integer(position) do
    _exists = State.get()
    now = DateTime.utc_now()

    Repo.update_all(from(s in State, where: s.id == 1),
      set: [cursor: position, anchor: event, updated_at: now]
    )

    :ok
  end

  @doc """
  `:ok` when the event is still there, or none has been read. `:unknown` when
  the control API did not say. `:paused` when the service is paused, which a
  changed event does.
  """
  @spec check() :: :ok | :unknown | :paused
  def check do
    case State.get() do
      %State{anchor: nil} ->
        :ok

      %State{anchor: anchor, cursor: cursor} ->
        case Client.call(%{method: :get, path: "/events?after=#{cursor - 1}&limit=1"}) do
          {:ok, answer} -> compare(answer, anchor)
          {:error, :no_answer} -> :unknown
          {:error, {:paused, _reason}} -> :paused
        end
    end
  end

  defp compare(%Answer{status: 200, body: %{"events" => events}}, anchor) when is_list(events) do
    case events do
      [%{} = event | _none] ->
        if Map.take(event, @compared) == Map.take(anchor, @compared),
          do: :ok,
          else: pause("the last event read has changed")

      [] ->
        pause("the last event read is gone")
    end
  end

  defp compare(%Answer{status: 410}, _anchor), do: pause("the events cursor is unknown (410)")

  defp compare(%Answer{status: status}, _anchor) when status in [401, 429],
    do: pause("the credential was refused (#{status})")

  defp compare(%Answer{status: status}, _anchor) when status >= 500, do: :unknown
  defp compare(%Answer{}, _anchor), do: pause("an answer was not recognised")

  defp pause(reason) do
    State.pause(reason)
    :paused
  end
end
