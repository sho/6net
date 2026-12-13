defmodule Sixnet.Ledger.Reducer do
  @moduledoc """
  A ledger's fold: one subject's whole stream in, that subject's state out.

  `Sixnet.Ledger.replay/2` reads a subject's events oldest-first and hands
  the list to `reduce/1`. The result is what the projection row is supposed to
  say — a parity test compares the two, and
  `Sixnet.Ledger.rebuild/3` writes the row back from it.

  Two rules make a reducer worth having:

    * **Total.** `reduce([])` returns the initial state rather than raising or
      returning `nil`, so a subject with no events replays to "nothing has
      happened yet" and not to a crash.
    * **Pure.** It reads the events it was handed and nothing else. A fold that
      queries the database cannot be replayed against a stream from another
      point in time.

  Declared on a `Sixnet.Ledger.Spec` as `reducer:`. A spec with no reducer
  replays to `{:error, :no_reducer}` — an audit-only ledger, whose events are
  evidence rather than state.
  """

  @doc "Folds one subject's stream, oldest event first, into that subject's state."
  @callback reduce([struct()]) :: term()
end
