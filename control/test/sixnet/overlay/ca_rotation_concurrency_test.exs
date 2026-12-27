defmodule Sixnet.Overlay.CARotationConcurrencyTest do
  @moduledoc """
  The moves between roots, on real connections rather than sandboxed ones.

  Two things here are check-then-act and only show their faults when two
  connections are really racing:

    * two operators staging at once must leave one staged root, not two — a
      node is told to trust at most two roots, and the count is read before
      the mint;
    * a gateway asking for a certificate at the moment issuance moves must be
      given one, under one root or the other. It asks when it starts, and a
      refusal then stops it.

  A sandboxed test shares one connection, so writers serialise for free and
  neither fault can appear. This runs unsandboxed, the way
  `Sixnet.Overlay.CAConcurrencyTest` does, and deletes the roots it committed.
  """

  use ExUnit.Case, async: false

  require Record

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Repo

  Record.defrecordp(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @writers 5

  setup do
    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(CAKey) end)
    end)

    :ok
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp issue, do: CA.issue_gateway_cert(hostname: "sixnet.internal", addresses: ["fd06:6e7::1"])

  defp issuer_name(%{certificate_pem: pem}) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)

    {:rdnSequence, [[{:AttributeTypeAndValue, {2, 5, 4, 3}, {_type, name}}]]} =
      der
      |> :public_key.pkix_decode_cert(:otp)
      |> otp_certificate(:tbsCertificate)
      |> tbs_certificate(:issuer)

    to_string(name)
  end

  test "concurrent stages leave one staged root, and the rest are told why" do
    {:ok, _first} = unboxed(fn -> CA.ensure_root() end)

    results =
      1..@writers
      |> Enum.map(fn _writer -> Task.async(fn -> unboxed(fn -> CA.stage() end) end) end)
      |> Task.await_many(30_000)

    assert [{:ok, staged}] = Enum.filter(results, &match?({:ok, _root}, &1))

    assert Enum.count(results, &(&1 == {:error, :rotation_in_progress})) == @writers - 1,
           "expected every other stage to be refused, got: #{inspect(results)}"

    assert Enum.map(unboxed(fn -> CA.roots() end), & &1.state) == [:issuing, :staged]
    assert staged.state == :staged
  end

  test "a certificate asked for while issuance is moving is issued, under the root it moved to" do
    {:ok, _first} = unboxed(fn -> CA.ensure_root() end)
    {:ok, second} = unboxed(fn -> CA.stage() end)
    test = self()

    # Issuance has moved in this transaction and the transaction is still
    # open: the issuing row is held, and nobody else can see the move yet.
    mover =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {:ok, _moved} = CA.activate()
            send(test, :moved)

            receive do
              :commit -> :ok
            after
              10_000 -> Repo.rollback(:never_told_to_commit)
            end
          end)
        end)
      end)

    assert_receive :moved, 10_000

    asker = Task.async(fn -> unboxed(fn -> issue() end) end)

    # It waits on the move rather than answering from the root that is on its
    # way out.
    assert Task.yield(asker, 300) == nil

    send(mover.pid, :commit)
    assert {:ok, :ok} = Task.await(mover, 10_000)

    assert {:ok, leaf} = Task.await(asker, 10_000)
    assert issuer_name(leaf) == second.name

    assert %DateTime{} =
             Enum.find(unboxed(fn -> CA.roots() end), &(&1.id == second.id)).last_issued_at
  end
end
