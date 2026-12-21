defmodule SixnetAccounts.OrgsContractTest do
  @moduledoc """
  Two people share an organisation, against a real control API, with the
  first answer to every changing call lost on its way back. Left out of
  `mix test`; see `SixnetAccounts.ControlContractTest` for how to run it.

  It passes only if every lost answer is recovered: each command is sent
  again with its key, and the control API answers it as it did the first
  time. The control API's own answers then show that it matches: removing
  somebody who was a member answers 200, and removing them again 404.
  """

  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.Command
  alias SixnetAccounts.Control.Events
  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites

  @moduletag :contract

  defmodule Lossy do
    @moduledoc """
    Forwards each call to the real control API, and loses the first answer to
    every idempotency key, as a broken connection would.
    """

    def start(url) do
      Agent.start_link(fn -> %{url: url, seen: MapSet.new(), lost: []} end, name: __MODULE__)
    end

    def lost, do: Agent.get(__MODULE__, & &1.lost)

    def call(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      url = Agent.get(__MODULE__, & &1.url)

      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string

      headers =
        for {name, value} <- conn.req_headers,
            name in ~w(authorization accept content-type idempotency-key) or
              String.starts_with?(name, "x-sixnet-actor-"),
            do: {name, value}

      response =
        Req.request!(
          method: conn.method,
          url: String.trim_trailing(url, "/") <> conn.request_path <> query,
          headers: headers,
          body: body,
          retry: false,
          redirect: false,
          decode_body: false
        )

      first? =
        key != nil and
          Agent.get_and_update(__MODULE__, fn state ->
            if key in state.seen,
              do: {false, state},
              else:
                {true,
                 %{
                   state
                   | seen: MapSet.put(state.seen, key),
                     lost: [{conn.method, step(key)} | state.lost]
                 }}
          end)

      if first? do
        Req.Test.transport_error(conn, :timeout)
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(response.status, response.body)
      end
    end

    defp step(key), do: key |> String.split(":") |> List.last()
  end

  setup do
    url = System.fetch_env!("CONTRACT_CONTROL_URL")
    credential = System.fetch_env!("CONTRACT_CONTROL_CREDENTIAL")
    {:ok, _agent} = Lossy.start(url)
    ControlStub.configure(base_url: url, credential: credential, plug: &Lossy.call/1)
    :ok
  end

  # Every lane, again and again, as its jobs would, until nothing is left.
  defp deliver_all(tries \\ 30) do
    Repo.update_all(from(c in Command, where: c.state in ^Command.unfinished()),
      set: [next_attempt_at: nil]
    )

    lanes =
      Repo.all(
        from(c in Command,
          where: c.state in ^Command.unfinished(),
          distinct: true,
          select: c.lane
        )
      )

    results = for lane <- lanes, do: Lanes.deliver(lane)
    refute :paused in results, State.get().paused_reason || ""
    refute :stopped in results

    cond do
      lanes == [] -> :ok
      tries == 0 -> flunk("not delivered: #{inspect(results)}")
      true -> deliver_all(tries - 1)
    end
  end

  defp last(lane, kind, account_id) do
    Repo.one!(
      from(c in Command,
        where: c.lane == ^lane and c.kind == ^kind and c.account_id == ^account_id,
        order_by: [desc: c.seq],
        limit: 1
      )
    )
  end

  # Asked directly, without losing anything, under a key of its own.
  defp direct(method, path) do
    ControlStub.configure(plug: nil)

    answer =
      Client.call(%{method: method, path: path, key: "contract:#{UUIDv7.generate()}", actor: nil})

    ControlStub.configure(plug: &Lossy.call/1)
    answer
  end

  test "two people share an organisation, and the control API matches after lost answers" do
    bob = account!()
    ada = account!()

    # Bob makes Acme. Ada accepts its invitation before she has any device.
    {:ok, acme} = Orgs.create(bob, "Acme")
    {:ok, _invite, token} = Invites.create(bob, acme.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, token, unique_caller())
    deliver_all()

    acme = Repo.reload!(acme)
    assert acme.prefix =~ ~r{/80\z}

    assert {:ok, %{status: 200, body: network}} =
             Client.call(%{method: :get, path: "/networks/#{acme.id}"})

    assert network["name"] == "Acme" and network["slug"] == acme.slug and
             network["closed_at"] == nil

    for person <- [bob, ada] do
      add = last(acme.id, :add_member, person.id)
      assert %{state: :delivered, lost_answer: true, last_answer: %{"status" => 200}} = add
    end

    # Ada leaves. The removal's first answer is lost, and the one heard is
    # the control API's own first answer, a 200: she was a member there.
    {:ok, _org} = Orgs.leave(ada, acme.id)
    deliver_all()

    assert %{state: :delivered, last_answer: %{"status" => 200}} =
             last(acme.id, :remove_member, ada.id)

    assert {:ok, %{status: 404, error: "not_found"}} =
             direct(:delete, "/networks/#{acme.id}/members/#{ada.id}")

    # Invited back, she is a member again; the add is sent again with its key.
    {:ok, _invite, token} = Invites.create(bob, acme.id, nil)
    assert {:ok, :joined, _org} = Invites.accept(ada, token, unique_caller())
    deliver_all()

    # What the events consumer reads for a network: no devices yet.
    assert {:ok, %{status: 200, body: %{"nodes" => []}}} =
             Client.call(%{method: :get, path: "/networks/#{acme.id}/nodes"})

    # The events consumer reads this tenant's feed, and nothing pauses it.
    assert Events.poll(wait: 0) == :ok
    refute State.paused?()

    # Bob closes Acme; then both delete their accounts. Ada is removed from
    # the closed network by name, and each person is removed last.
    {:ok, _org} = Orgs.close(bob, acme.id)
    deliver_all()

    assert {:ok, %{status: 200, body: %{"closed_at" => closed}}} =
             Client.call(%{method: :get, path: "/networks/#{acme.id}"})

    assert closed

    assert {:ok, _lanes} = Closing.close(ada.id, :deleted)
    assert {:ok, _lanes} = Closing.close(bob.id, :deleted)
    deliver_all()

    assert %{state: :delivered, last_answer: %{"status" => 200}} =
             last(acme.id, :remove_member, ada.id)

    for person <- [ada, bob] do
      assert %{state: :closed, email: nil} = Repo.reload!(person)
      assert %{state: :delivered} = last(person.id, :remove_person, person.id)
    end

    # Every kind of call lost an answer, and each was recovered.
    lost = Lossy.lost()

    for step <- [
          {"PUT", "network"},
          {"PUT", "person"},
          {"PUT", "member"},
          {"DELETE", "member"},
          {"PUT", "closure"},
          {"DELETE", "person"}
        ] do
      assert step in lost, "no answer was lost for #{inspect(step)}"
    end

    refute State.paused?()
  end
end
