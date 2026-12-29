defmodule Sixnet.TracedCalls do
  @moduledoc """
  The calls a run made of some functions: each in order, with what it was
  given, who called, and what it returned.

  For a test that holds code to what it asks for, or to how often it asks,
  where the answer would be the same either way: a saving that nothing but a
  count can see.
  """

  import ExUnit.Assertions

  @type call :: %{
          function: mfa(),
          arguments: [term()],
          caller: mfa() | :undefined,
          returned: term()
        }

  @doc """
  Runs `run` in the calling process and returns the calls that process made
  of `functions`, each a `{module, name, arity}`, in the order it made them.

  A call that did not return, because it raised, has `:returned` unset.
  """
  @spec during([mfa()], (-> term())) :: [call()]
  def during(functions, run) when is_list(functions) and is_function(run, 0) do
    test = self()
    # A process is not sent the trace of its own calls, so another keeps them.
    tracer = spawn_link(fn -> keep(test, [], %{}) end)
    for {module, _name, _arity} <- functions, do: Code.ensure_loaded!(module)
    # Who called is sent with the call, and what it returned when it does.
    sent = [{:_, [], [{:return_trace}, {:message, {:caller}}]}]
    for function <- functions, do: assert(:erlang.trace_pattern(function, sent, []) == 1)
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      run.()
    after
      :erlang.trace(self(), false, [:call])
      for function <- functions, do: :erlang.trace_pattern(function, false, [])
    end

    delivery = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _pid, ^delivery}, 30_000
    send(tracer, :calls)
    assert_receive {:calls, calls}, 30_000
    calls
  end

  # `made` is every call by the order it was made in, and `open` those that
  # have not returned, the last made first. A return is of the last call of
  # its function still open: one made after it that is still open raised.
  defp keep(test, open, made) do
    receive do
      {:trace, _pid, :call, {module, name, arguments}, caller} ->
        function = {module, name, length(arguments)}
        at = map_size(made)
        call = %{function: function, arguments: arguments, caller: caller}
        keep(test, [{at, function} | open], Map.put(made, at, call))

      {:trace, _pid, :return_from, function, returned} ->
        case Enum.drop_while(open, fn {_at, opened} -> opened != function end) do
          [{at, ^function} | earlier] ->
            keep(test, earlier, Map.update!(made, at, &Map.put(&1, :returned, returned)))

          [] ->
            keep(test, [], made)
        end

      :calls ->
        send(test, {:calls, for(at <- 0..(map_size(made) - 1)//1, do: Map.fetch!(made, at))})
    end
  end
end
