defmodule SixnetWeb.Api.NodeSettingsTest do
  @moduledoc """
  `GET /api/v1/node-settings`: the sign-in origin and the head's address that
  control names to a tenant's nodes today.
  """

  # Not async: the installation's settings are the application's.
  use SixnetWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Head
  alias Sixnet.Repo
  alias Sixnet.Tenants

  @path "/node-settings"
  @keys ~w(head_url login_origin login_origin_error login_origin_from)
  @own "https://login.example"
  @installation "https://control.example"
  @head "https://head.example"
  @internal "http://head.internal:8080"

  setup do
    origin = Application.get_env(:sixnet, :login_origin)
    head = Application.fetch_env!(:sixnet, Head)

    on_exit(fn ->
      installation!(origin)
      Application.put_env(:sixnet, Head, head)
    end)

    installation!(@installation)

    Application.put_env(
      :sixnet,
      Head,
      Keyword.merge(head, base_url: @internal, public_url: @head)
    )

    :ok
  end

  defp installation!(nil), do: Application.delete_env(:sixnet, :login_origin)
  defp installation!(origin), do: Application.put_env(:sixnet, :login_origin, origin)

  defp public_head!(url) do
    head = Application.fetch_env!(:sixnet, Head)
    Application.put_env(:sixnet, Head, Keyword.put(head, :public_url, url))
  end

  defp tenant!(origin \\ nil) do
    name = "tenant-#{System.unique_integer([:positive])}"
    {:ok, tenant, credential} = Tenants.create(name, login_origin: origin)
    %{tenant: tenant, credential: credential}
  end

  # Every answer has the four keys and no other.
  defp settings(%{credential: credential}) do
    answer = call!(credential, :get, @path, 200)
    assert Enum.sort(Map.keys(answer)) == @keys
    answer
  end

  defp origin(tenant),
    do: tenant |> settings() |> Map.take(~w(login_origin login_origin_from login_origin_error))

  defp named(origin, from),
    do: %{"login_origin" => origin, "login_origin_from" => from, "login_origin_error" => nil}

  defp unnamed(error),
    do: %{
      "login_origin" => nil,
      "login_origin_from" => "installation",
      "login_origin_error" => error
    }

  test "a tenant's own origin is the tenant's, whatever the installation's is" do
    tenant = tenant!(@own)

    for installation <- [@installation, nil, "http://login.example"] do
      installation!(installation)
      assert origin(tenant) == named(@own, "tenant")
    end
  end

  test "a tenant with none is answered the installation's, as a config names it" do
    tenant = tenant!()
    assert origin(tenant) == named(@installation, "installation")

    installation!(" https://user:secret@control.example:8443/sign-in?a=b ")
    assert origin(tenant) == named("https://control.example:8443", "installation")
  end

  test "an origin that is changed is answered as it is now" do
    %{tenant: tenant} = made = tenant!()
    {:ok, _tenant} = Tenants.set_login_origin(tenant, @own)
    assert origin(made) == named(@own, "tenant")
    {:ok, _tenant} = Tenants.set_login_origin(tenant, nil)
    assert origin(made) == named(@installation, "installation")
  end

  test "where no origin is set there is none, which is no error of the call" do
    installation!(nil)
    tenant = tenant!()
    assert origin(tenant) == unnamed("missing_login_origin")
    assert settings(tenant)["head_url"] == @head
  end

  test "an installation's setting that is no origin is not shown" do
    tenant = tenant!()

    for setting <- ["http://secret.example", "secret.example", "   "] do
      installation!(setting)
      assert origin(tenant) == unnamed("invalid_login_origin")
      refute call(tenant.credential, :get, @path).resp_body =~ "secret"
    end

    assert settings(tenant)["head_url"] == @head
  end

  test "the head's address is the one an enrolment gives" do
    platform!()
    %{credential: credential} = tenant = tenant!()
    network = network!(credential)
    path = "/networks/#{network}/subjects/#{machine!(credential, network)}/enrollments"
    %{"enrollment" => %{"head_url" => given}} = call!(credential, :post, path, 201)

    assert given == @head
    assert settings(tenant)["head_url"] == given
  end

  test "the head's internal address is never answered" do
    tenant = tenant!()

    for unset <- [nil, "", "  "] do
      public_head!(unset)
      assert %{"head_url" => nil, "login_origin" => @installation} = settings(tenant)
      refute call(tenant.credential, :get, @path).resp_body =~ "internal"
    end
  end

  test "a tenant is answered its own origin and not another's" do
    [one, two] = [tenant!("https://one.example"), tenant!("https://two.example")]
    assert origin(one) == named("https://one.example", "tenant")
    assert origin(two) == named("https://two.example", "tenant")
    assert origin(tenant!()) == named(@installation, "installation")

    # Nothing in the call names a tenant but the credential.
    asked = "#{@path}?tenant_id=#{two.tenant.id}"
    assert call!(one.credential, :get, asked, 200) == settings(one)
  end

  test "without a tenant's credential nothing is answered" do
    %{tenant: tenant, credential: credential} = tenant!(@own)
    Repo.update!(Ecto.Changeset.change(tenant, disabled_at: DateTime.utc_now()))

    bare = build_conn() |> get("/api/v1" <> @path)
    wrong = call(tenant!(@own).credential <> "x", :get, @path)

    for conn <- [bare, wrong, call(credential, :get, @path)] do
      assert {conn.status, conn.resp_body} == {401, ~s({"error":"unauthorized"})}
    end
  end

  test "the origin is the one in the config the tenant's node is given" do
    platform!()

    for origin <- [@own, nil] do
      %{credential: credential} = tenant = tenant!(origin)
      assert given(credential) == {:ok, settings(tenant)["login_origin"]}
    end

    installation!(nil)
    %{credential: credential} = tenant = tenant!()
    assert is_nil(settings(tenant)["login_origin"])
    assert capture_log(fn -> assert given(credential) == :error end) =~ "missing_login_origin"
  end

  # The origin a new node of the tenant's is given, if its config names one.
  defp given(credential) do
    network = network!(credential)
    path = "/networks/#{network}/subjects/#{machine!(credential, network)}/enrollments"
    %{"enrollment" => material} = call!(credential, :post, path, 201)
    %{id: node} = register!(material)
    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)
    world = call!(credential, :get, "/networks/#{network}/nodes/#{node}/world", 200)
    Map.fetch(world["config"]["rendered"], "origin")
  end
end
