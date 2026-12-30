defmodule SixnetAccounts.Control.Lanes do
  @moduledoc """
  Delivers a lane's commands: strictly in order, one worker at a time, and
  each exactly once as far as the control API is concerned.

  ## The lease

  A worker takes the lane for 60 seconds and renews that before each call,
  which can last 15. Everything it writes is written in a transaction that
  first finds its own token still on the lane (`hold/3`). A worker that lost
  the lane can therefore record nothing, and a call of its that still arrives
  carries the same key as its successor's, so it changes nothing either.

  ## Keys

  The control API keeps a key for seven days. A command that is still not
  delivered six days after it was first sent is given a new one, but only when
  no call can still be on its way: the last has been over for more than five
  minutes, longer than a call lasts and than the control API holds a key for a
  caller that died. Until then nothing is sent, since each try would start the
  five minutes again.
  """

  import Ecto.Query
  import SixnetAccounts.Control.Clock

  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.Lane
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Control.Verdict
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Device
  alias SixnetAccounts.Orgs.Org
  alias SixnetAccounts.Orgs.Share
  alias SixnetAccounts.Repo

  @lease_seconds 60
  @call_seconds 15
  @key_days 6
  @quiet_seconds 300
  @longest_wait_seconds 300
  # How soon to look again at a person whose other lanes are not finished.
  @look_again_seconds 10

  @type result :: :done | {:later, seconds :: pos_integer()} | :busy | :stopped | :paused

  @doc """
  Delivers everything in the lane that can be delivered now.

    * `:done` - nothing is left;
    * `{:later, seconds}` - the first command has to wait that long;
    * `:busy` - another worker has the lane;
    * `:stopped`, `:paused` - an operator has to look first.
  """
  @spec deliver(Ecto.UUID.t()) :: result()
  def deliver(lane) do
    with :ok <- admitted(), {:ok, token} <- take(lane) do
      try do
        drain(lane, token)
      after
        give_back(lane, token)
      end
    end
  end

  defp admitted do
    with {:error, {:paused, _reason}} <- State.admit(), do: :paused
  end

  ## The lease

  defp take(lane) do
    token = Ecto.UUID.generate()

    query =
      from(l in Lane,
        where: l.lane == ^lane and is_nil(l.stopped_at),
        where: is_nil(l.lease_expires_at) or l.lease_expires_at < db_now(),
        update: [set: [lease_token: ^token, lease_expires_at: db_in(@lease_seconds)]]
      )

    case Repo.update_all(query, []) do
      {1, _rows} ->
        {:ok, token}

      {0, _rows} ->
        case Repo.get(Lane, lane) do
          nil -> :done
          %Lane{stopped_at: nil} -> :busy
          %Lane{} -> :stopped
        end
    end
  end

  defp give_back(lane, token) do
    Repo.update_all(from(l in Lane, where: l.lane == ^lane and l.lease_token == ^token),
      set: [lease_token: nil, lease_expires_at: nil]
    )
  end

  # Runs `fun` in a transaction that holds the lane, if it is still ours. The
  # organisation's row comes first, as it does for whoever writes a command.
  defp hold(%Command{} = command, token, fun) do
    Repo.transact(fn ->
      org = if command.org_id, do: Orgs.lock(command.org_id)

      ours =
        from(l in Lane,
          where: l.lane == ^command.lane and l.lease_token == ^token,
          lock: "FOR UPDATE"
        )

      if Repo.exists?(ours), do: {:ok, fun.(org)}, else: {:error, :lease_lost}
    end)
  end

  # The same command, at the same epoch, and still to be done.
  defp write(%Command{id: id, key_epoch: epoch}, changes) do
    changes = Keyword.put(changes, :updated_at, DateTime.utc_now())

    query =
      from(c in Command,
        where: c.id == ^id and c.key_epoch == ^epoch and c.state in ^Command.unfinished(),
        select: c
      )

    case Repo.update_all(query, set: changes) do
      {1, [command]} -> command
      {0, _rows} -> Repo.rollback(:lease_lost)
    end
  end

  ## One command after another

  defp drain(lane, token) do
    case Commands.next(lane) do
      nil ->
        :done

      command ->
        with :ok <- due(command), {:ok, command} <- fresh_key(command, token) do
          case send_command(command, token) do
            :next -> drain(lane, token)
            {:error, :lease_lost} -> :busy
            other -> other
          end
        else
          {:error, :lease_lost} -> :busy
          later -> later
        end
    end
  end

  defp due(%Command{kind: :remove_person, account_id: account_id} = command) do
    if Commands.named_in_a_lane?(account_id),
      do: {:later, @look_again_seconds},
      else: due_at(command.next_attempt_at)
  end

  defp due(command), do: due_at(command.next_attempt_at)

  defp due_at(nil), do: :ok

  defp due_at(at) do
    case DateTime.diff(at, DateTime.utc_now(), :millisecond) do
      ms when ms > 0 -> {:later, div(ms, 1_000) + 1}
      _past -> :ok
    end
  end

  defp fresh_key(%Command{first_sent_at: nil} = command, _token), do: {:ok, command}

  defp fresh_key(command, token) do
    now = DateTime.utc_now()

    if DateTime.diff(now, command.first_sent_at) < @key_days * 86_400 do
      {:ok, command}
    else
      case quiet_for(command, now) do
        seconds when seconds > @quiet_seconds ->
          hold(command, token, fn _org ->
            write(command, key_epoch: command.key_epoch + 1, first_sent_at: nil)
          end)

        seconds ->
          {:later, @quiet_seconds - seconds + 1}
      end
    end
  end

  # A call whose end was never written was over when its time was up.
  defp quiet_for(%Command{last_sent_at: sent, last_ended_at: ended}, now) do
    if ended != nil and DateTime.compare(ended, sent) != :lt,
      do: DateTime.diff(now, ended),
      else: DateTime.diff(now, DateTime.add(sent, @call_seconds))
  end

  ## One command

  defp send_command(command, token) do
    # A try that is still unanswered may have taken effect.
    lost = command.lost_answer or command.state == :unanswered
    run(Commands.steps(command), nil, %{command | lost_answer: lost}, command, token)
  end

  # No step left, or none needed: it is in force.
  defp run([], answer, command, _before, token) do
    settled(hold(command, token, fn org -> delivered(command, org, answer) end))
  end

  defp run([step | rest], previous, command, before, token) do
    case step.(previous) do
      nil ->
        run([], nil, command, before, token)

      # What was read says the command cannot be carried out as it must be.
      # It is not, the lane goes on, and an operator is told which.
      {:refuse, alarm} ->
        settled(
          hold(command, token, fn _org ->
            write(command, state: :refused)
            refused(command)
            Alarm.sound(alarm, lane: command.lane, command: command.id)
            :next
          end)
        )

      step ->
        with {:ok, command} <- begin_call(command, token) do
          case Client.call(call(command, step)) do
            {:error, {:paused, _reason}} ->
              not_sent(command, before, token)

            answer ->
              command
              |> hold(token, fn org -> record(command, step, answer, rest, org) end)
              |> settled()
              |> case do
                {:continue, body} -> run(rest, body, command, command, token)
                other -> other
              end
          end
        end
    end
  end

  defp call(_command, %{method: :get} = step), do: Map.take(step, [:method, :path])

  defp call(command, step) do
    step
    |> Map.take([:method, :path, :body])
    |> Map.merge(%{key: Commands.key(command, step), actor: command.actor})
  end

  defp settled({:ok, outcome}), do: outcome
  defp settled({:error, :lease_lost}), do: {:error, :lease_lost}

  # Written before the call, so that a worker that dies during it leaves a
  # command that is known to be unanswered.
  defp begin_call(command, token) do
    hold(command, token, fn _org ->
      Repo.update_all(
        from(l in Lane,
          where: l.lane == ^command.lane,
          update: [set: [lease_expires_at: db_in(@lease_seconds)]]
        ),
        []
      )

      now = DateTime.utc_now()

      write(command,
        state: :unanswered,
        lost_answer: command.lost_answer,
        first_sent_at: command.first_sent_at || now,
        last_sent_at: now
      )
    end)
  end

  # The service was paused between taking the lane and calling. This call was
  # not sent, so the command is as it was `before`.
  defp not_sent(command, before, token) do
    fields = [:state, :lost_answer, :first_sent_at, :last_sent_at]
    was = before |> Map.take(fields) |> Map.to_list()
    hold(command, token, fn _org -> write(command, was) end)
    :paused
  end

  # What one answer means, and the writing down of it.
  defp record(command, step, answer, rest, org) do
    verdict = Verdict.decide(step.role, answer, step.confirm, Commands.facts(command))
    command = write(command, [last_ended_at: DateTime.utc_now()] ++ summary(answer))

    case verdict do
      :done when rest == [] ->
        {:ok, %Answer{body: body}} = answer
        delivered(command, org, body)

      :done ->
        {:ok, %Answer{body: body}} = answer
        {:continue, body}

      # Nothing to act on in a removal's own answer.
      :already_gone ->
        delivered(command, org, nil)

      :retry ->
        try_again(command, :unanswered)

      {:wait, reason} ->
        Alarm.sound(:no_room_for_network, reason: reason, org: command.org_id)
        try_again(command, :waiting)

      :new_slug ->
        write(command, state: :cancelled)
        replacement = Commands.replace_slug(command, org)
        # A taken slug is rare. Several in a row are something else.
        if replacement.attempts < 3, do: :next, else: try_again(replacement, :queued)

      :cancel ->
        write(command, state: :cancelled)
        :next

      :refuse ->
        write(command, state: :refused)
        refused(command)
        :next

      {:stop, reason} ->
        write(command, state: :waiting)

        Repo.update_all(from(l in Lane, where: l.lane == ^command.lane),
          set: [stopped_at: DateTime.utc_now(), stopped_reason: reason]
        )

        Alarm.sound(:lane_stopped, lane: command.lane, command: command.id, reason: reason)
        :stopped

      {:pause, reason} ->
        write(command, state: :waiting)
        State.pause("#{reason}, for #{command.kind} #{command.id}")
        :paused
    end
  end

  defp summary({:ok, answer}), do: [last_answer: Answer.summary(answer)]
  defp summary({:error, :no_answer}), do: [last_answer: nil]

  defp try_again(command, state) do
    attempts = command.attempts + 1
    wait = min(5 * Integer.pow(2, min(attempts - 1, 10)), @longest_wait_seconds)
    at = DateTime.add(DateTime.utc_now(), wait)
    write(command, state: state, attempts: attempts, next_attempt_at: at)
    {:later, wait}
  end

  defp delivered(command, org, body) do
    write(command, state: :delivered, delivered_at: DateTime.utc_now(), next_attempt_at: nil)
    took_effect(command, org, body)
    :next
  end

  # What we keep of an answer.
  defp took_effect(%Command{kind: :put_network}, %Org{} = org, %{"prefix" => prefix}),
    do: org |> Ecto.Changeset.change(prefix: prefix) |> Repo.update!()

  defp took_effect(%Command{kind: :share_port, body: %{"share_id" => id}}, _org, %{
         "id" => service
       }),
       do: Repo.update_all(from(s in Share, where: s.id == ^id), set: [service_id: service])

  # The person is gone there, so the account's closing is finished.
  defp took_effect(%Command{kind: :remove_person, account_id: id}, _org, _body),
    do: Closing.finish(id)

  # Only the claim that was let go of is marked: the account's row for the
  # node, and that row only while it is still the claim the command named or
  # the control API named for it. The node may be another account's by now,
  # or this one's again by a later enrolment, and neither was removed. A row
  # that names no claim is one written before claims were named, and is the
  # account's only one.
  defp took_effect(%Command{kind: :remove_device} = command, _org, answer) do
    %Command{account_id: owner, body: %{"node_id" => node} = body} = command
    now = DateTime.utc_now()

    released =
      case {body["enrollment_id"], answer} do
        {claim, _answer} when is_binary(claim) -> claim
        {nil, %{"id" => claim, "node_id" => ^node}} when is_binary(claim) -> claim
        _none -> nil
      end

    theirs =
      from(d in Device,
        where: d.node_id == ^node and d.account_id == ^owner and is_nil(d.removed_at)
      )

    theirs =
      if released,
        do: where(theirs, [d], is_nil(d.enrollment_id) or d.enrollment_id == ^released),
        else: where(theirs, [d], is_nil(d.enrollment_id))

    # A removal that was refused before is not what the row has to say now.
    Repo.update_all(theirs, set: [removed_at: now, removal_refused_at: nil, updated_at: now])
  end

  defp took_effect(_command, _org, _body), do: :ok

  # A share the control API refused is not in force, so it is not live here
  # either: the port can be shared again, and nothing will close it later. One
  # that is asked for again behind it goes by that answer.
  defp refused(%Command{kind: :share_port, body: %{"share_id" => id}} = command) do
    now = DateTime.utc_now()

    asked_again =
      from(c in Command,
        where: c.lane == ^command.lane and c.kind == :share_port and c.seq > ^command.seq,
        where: c.state in ^Command.unfinished(),
        where: fragment("?->>'share_id'", c.body) == ^id
      )

    Repo.update_all(
      from(s in Share, where: s.id == ^id and is_nil(s.removed_at) and not exists(asked_again)),
      set: [removed_at: now, updated_at: now]
    )
  end

  # A removal of a device that was refused leaves the device there, and the
  # account's row for it says so: it is shown to its owner as needing
  # attention, and the events reader does not ask for the same removal again
  # (`SixnetAccounts.Control.Events`). The row is the one the command meant,
  # as for a removal that took effect.
  defp refused(%Command{kind: :remove_device} = command) do
    %Command{account_id: owner, body: %{"node_id" => node} = body} = command
    now = DateTime.utc_now()

    theirs =
      from(d in Device,
        where: d.node_id == ^node and d.account_id == ^owner,
        where: is_nil(d.removed_at) and is_nil(d.removal_refused_at)
      )

    theirs =
      case body["enrollment_id"] do
        nil -> theirs
        claim -> where(theirs, [d], is_nil(d.enrollment_id) or d.enrollment_id == ^claim)
      end

    Repo.update_all(theirs, set: [removal_refused_at: now, updated_at: now])
  end

  defp refused(_command), do: :ok
end
