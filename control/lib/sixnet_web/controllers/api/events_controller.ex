defmodule SixnetWeb.Api.EventsController do
  @moduledoc """
  The tenant's events feed: what changed in its networks since a cursor.

  A client keeps the `cursor` of the last answer it finished with and sends it
  as `after`. See `Sixnet.Events.Feed`.
  """

  use SixnetWeb.Api.Reply

  alias Sixnet.Events.Feed

  @default_limit 100
  # Well inside the 60 seconds the proxy already allows the head.
  @max_wait_seconds 30

  def index(conn, params) do
    with {:ok, cursor} <- number(params["after"], 0, 0..9_223_372_036_854_775_807),
         {:ok, limit} <- number(params["limit"], @default_limit, 1..Feed.max_limit()),
         {:ok, wait} <- number(params["wait"], 0, 0..@max_wait_seconds),
         {:ok, events} <- Feed.await(conn.assigns.tenant, cursor, limit, wait * 1_000) do
      {200, %{events: Enum.map(events, &event/1), cursor: last(events, cursor)}}
    else
      {:error, reason} -> refuse(reason)
    end
  end

  defp event(event) do
    Map.take(event, [:position, :network_id, :resource, :record_id, :occurred_at])
  end

  defp last([], cursor), do: cursor
  defp last(events, _cursor), do: List.last(events).position

  defp number(nil, default, _range), do: {:ok, default}

  defp number(value, _default, range) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> if number in range, do: {:ok, number}, else: {:error, :invalid}
      _not_a_number -> {:error, :invalid}
    end
  end

  defp number(_value, _default, _range), do: {:error, :invalid}
end
