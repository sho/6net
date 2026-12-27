defmodule Sixnet.Overlay.CARotationMigrationTest do
  @moduledoc """
  The migration that lets `overlay_ca_keys` hold a second root, run down and up
  over a root that exists.

  An installation has one root when this runs, nodes that pin it and a gateway
  serving a certificate it signed. So what matters is what does NOT change: the
  root's certificate and key, and the document a node is given.
  """

  # Not async: it locks and alters tables until its transaction ends.
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.CertificateAssertions
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CARotation
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.RenderWorker

  @file_name "20261228000100_rotate_overlay_ca_roots.exs"
  @version 20_261_228_000_100

  setup_all do
    path = Application.app_dir(:sixnet, "priv/repo/migrations/#{@file_name}")
    [{migration, _beam}] = Code.require_file(path) || Code.compile_file(path)
    %{migration: migration}
  end

  setup do
    login_origin = Application.get_env(:sixnet, :login_origin)
    Application.put_env(:sixnet, :login_origin, "https://login.example")

    on_exit(fn ->
      if login_origin,
        do: Application.put_env(:sixnet, :login_origin, login_origin),
        else: Application.delete_env(:sixnet, :login_origin)
    end)

    stub_head!()

    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {laptop, _grant} = user_node_fixture(scope)
    nodes = [gateway.node, laptop]
    Enum.each(nodes, &render/1)
    Repo.delete_all(Oban.Job)

    %{nodes: nodes, laptop: laptop}
  end

  # As `mix ecto.migrate` does it, in a transaction of its own.
  defp migrate(migration, direction) do
    Repo.transaction(fn ->
      Ecto.Migration.Runner.run(
        Repo,
        Repo.config(),
        @version,
        migration,
        :forward,
        direction,
        direction,
        log: false
      )
    end)
  end

  defp render(node), do: perform_job(RenderWorker, %{"node_id" => node.id})

  defp run_queued do
    for job <- all_enqueued(worker: RenderWorker), do: perform_job(RenderWorker, job.args)
    Repo.delete_all(Oban.Job)
  end

  defp documents(nodes) do
    for node <- nodes do
      Repo.all(
        from(r in NodeConfigRevision,
          where: r.node_id == ^node.id,
          order_by: r.revision,
          select: {r.revision, r.rendered}
        )
      )
    end
  end

  # The rows as the release before this one reads and writes them.
  defp old_rows do
    Repo.query!("""
    SELECT id, label, certificate_pem, encrypted_private_key, not_before, not_after, retired_at
    FROM overlay_ca_keys ORDER BY inserted_at, id
    """).rows
  end

  defp columns do
    Repo.query!("""
    SELECT column_name FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'overlay_ca_keys'
    """).rows
    |> List.flatten()
    |> Enum.sort()
  end

  defp index do
    %{rows: [[definition]]} =
      Repo.query!(
        "SELECT indexdef FROM pg_indexes WHERE indexname = 'overlay_ca_keys_label_index'"
      )

    definition
  end

  defp states do
    Repo.query!("SELECT state FROM overlay_ca_keys ORDER BY inserted_at, id").rows
    |> List.flatten()
  end

  defp key_required? do
    Repo.query!("""
    SELECT is_nullable FROM information_schema.columns
    WHERE table_name = 'overlay_ca_keys' AND column_name = 'encrypted_private_key'
    """).rows == [["NO"]]
  end

  test "down and up again leaves the one root, and every node's document, as they were",
       ctx do
    [[_id, "root", certificate_pem, _key, _from, _to, nil]] = before = old_rows()
    documents = documents(ctx.nodes)

    # What a node holds is that certificate and not a byte more, which is what
    # the release before this one rendered.
    for [{_revision, document}] <- documents do
      assert document["gateway"]["ca_pem"] == certificate_pem
    end

    assert {:ok, _} = migrate(ctx.migration, :down)

    refute "state" in columns()
    assert index() =~ "WHERE (retired_at IS NULL)"
    assert key_required?()
    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('node_trust_reports')")
    assert old_rows() == before

    # Up, with nothing done in between: no operator step.
    assert {:ok, _} = migrate(ctx.migration, :up)

    assert old_rows() == before
    assert states() == ["issuing"]
    assert index() =~ "WHERE ((state)::text = 'issuing'::text)"
    refute key_required?()

    assert [%{state: :issuing, activated_at: nil, last_issued_at: nil, retired_at: nil}] =
             CA.roots()

    # The root is the same one to this release: what nodes are told to trust
    # is the same bytes, and a render writes nothing.
    assert CA.trust_pem() == certificate_pem
    Enum.each(ctx.nodes, &render/1)
    assert documents(ctx.nodes) == documents

    # And its key still opens and still signs.
    {:ok, leaf} = CA.issue_gateway_cert(hostname: "sixnet.internal", addresses: ["fd06:6e7::1"])
    assert_valid_chain(der(certificate_pem), [der(leaf.certificate_pem)])
  end

  test "a writer that knows nothing of states writes the issuing root, and only one" do
    Repo.query!("DELETE FROM overlay_ca_keys")

    # The release before this one, rolled back onto this schema, and the
    # import from Gentility: neither names `state`.
    insert = """
    INSERT INTO overlay_ca_keys
      (id, label, certificate_pem, encrypted_private_key, not_before, not_after, inserted_at, updated_at)
    VALUES (gen_random_uuid(), 'root', 'a certificate', 'a key', now(), now(), now(), now())
    """

    Repo.query!(insert)
    assert states() == ["issuing"]

    assert {:error, %Postgrex.Error{postgres: %{constraint: "overlay_ca_keys_label_index"}}} =
             Repo.query(insert)
  end

  test "down is refused while two roots are live", ctx do
    {:ok, _staged} = CARotation.stage()

    assert_raise Postgrex.Error,
                 ~r/cannot roll back: 2 certificate authority roots are live/,
                 fn ->
                   migrate(ctx.migration, :down)
                 end
  end

  test "down after a finished rotation keeps the root that issues and drops the retired one",
       ctx do
    {:ok, %{root: second}} = CARotation.stage()
    [first, _second] = CA.roots()
    {:ok, _moved} = CARotation.activate(second.fingerprint, force: true)
    {:ok, _leaf} = CA.issue_gateway_cert(hostname: "sixnet.internal", addresses: ["fd06:6e7::1"])
    {:ok, _retired} = CARotation.retire(first.fingerprint)
    run_queued()
    assert states() == ["retired", "issuing"]

    assert {:ok, _} = migrate(ctx.migration, :down)

    assert [[id, "root", certificate_pem, key, _from, _to, nil]] = old_rows()
    assert id == Ecto.UUID.dump!(second.id)
    assert certificate_pem == second.certificate_pem
    assert is_binary(key)
    assert key_required?()

    assert {:ok, _} = migrate(ctx.migration, :up)
    assert states() == ["issuing"]
    assert CA.trust_pem() == second.certificate_pem
  end

  test "a root somebody retired by hand before this ran is recorded as retired, without its key",
       ctx do
    assert {:ok, _} = migrate(ctx.migration, :down)

    # The live root stays. Beside it, a row with `retired_at` set, which
    # nothing in the release before this one writes.
    Repo.query!("""
    INSERT INTO overlay_ca_keys
      (id, label, certificate_pem, encrypted_private_key, not_before, not_after, retired_at,
       inserted_at, updated_at)
    SELECT gen_random_uuid(), label, certificate_pem, encrypted_private_key, not_before, not_after,
           now(), inserted_at - interval '1 day', now()
    FROM overlay_ca_keys
    """)

    assert {:ok, _} = migrate(ctx.migration, :up)

    assert Repo.query!("""
           SELECT state, encrypted_private_key IS NULL FROM overlay_ca_keys
           ORDER BY inserted_at, id
           """).rows == [["retired", true], ["issuing", false]]
  end

  defp der(pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    der
  end
end
