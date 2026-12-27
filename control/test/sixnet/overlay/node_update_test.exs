defmodule Sixnet.Overlay.NodeUpdateTest do
  use Sixnet.DataCase, async: false

  alias Sixnet.Overlay.NodeUpdate

  import ExUnit.CaptureLog

  setup do
    dir = Path.join(System.tmp_dir!(), "node-update-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    previous = Application.get_env(:sixnet, :node_release_dir)
    Application.put_env(:sixnet, :node_release_dir, dir)

    on_exit(fn ->
      Application.put_env(:sixnet, :node_release_dir, previous)
      File.rm_rf!(dir)
      Application.delete_env(:sixnet, :connector_min_version)
      Application.delete_env(:sixnet, :connector_latest_version)
      Application.delete_env(:sixnet, :connector_manifest_url)
    end)

    %{dir: dir}
  end

  # The client's suite reads the same file (internal/version), so the two put
  # any pair of versions in the same order and refuse the same strings.
  test "compare orders and refuses what the client's does" do
    %{"ascending" => groups, "invalid" => invalid} =
      "test/fixtures/connector/versions.json" |> File.read!() |> Jason.decode!()

    indexed = Enum.with_index(groups)

    for {group, i} <- indexed, a <- group, {other, j} <- indexed, b <- other do
      want =
        cond do
          i < j -> :lt
          i > j -> :gt
          true -> :eq
        end

      assert NodeUpdate.compare(a, b) == want, "#{a} against #{b}"
    end

    for version <- invalid do
      assert NodeUpdate.compare(version, "1.0.0") == :unknown, inspect(version)
      assert NodeUpdate.compare("1.0.0", version) == :unknown, inspect(version)
    end
  end

  test "compare is semver when both parse and :unknown otherwise" do
    assert NodeUpdate.compare("0.1.2", "0.1.10") == :lt
    assert NodeUpdate.compare("0.2.0", "0.1.10") == :gt
    assert NodeUpdate.compare("0.1.0+abc", "0.1.0+def") == :eq
    assert NodeUpdate.compare("server-d6464ff07f5d", "0.1.0") == :unknown
    assert NodeUpdate.compare(nil, "0.1.0") == :unknown
    assert NodeUpdate.compare("0.1.0", "") == :unknown
  end

  @manifest "https://github.com/sho/6net/releases/download/client/v0.1.40/manifest.json"

  test "current publishes the version, the floor and the manifest address an operator set" do
    Application.put_env(:sixnet, :connector_latest_version, " 0.1.40\n")
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")
    Application.put_env(:sixnet, :connector_manifest_url, " #{@manifest}\n")

    assert NodeUpdate.current() == %{
             latest_version: "0.1.40",
             min_version: "0.1.30",
             manifest_url: @manifest
           }
  end

  test "with nothing set, no update is advertised" do
    assert NodeUpdate.current() == %{latest_version: nil, min_version: nil, manifest_url: nil}

    assert NodeUpdate.release() == %{
             latest_version: nil,
             min_version: nil,
             manifest_url: nil,
             checksums: %{}
           }
  end

  test "the binaries this deployment holds do not make a release", %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    File.write!(Path.join(dir, "connector-linux-amd64"), "ELF-ish")

    assert NodeUpdate.release() == %{
             latest_version: nil,
             min_version: nil,
             manifest_url: nil,
             checksums: %{}
           }
  end

  test "a version with no manifest address is advertised without one" do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")

    assert %{latest_version: "0.1.40", manifest_url: nil} = NodeUpdate.current()
  end

  test "a manifest address with no version is not published: it is the manifest of no release" do
    Application.put_env(:sixnet, :connector_manifest_url, @manifest)

    assert NodeUpdate.current() == %{latest_version: nil, min_version: nil, manifest_url: nil}
  end

  test "this service names the operator's address and none of its own" do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    Application.put_env(:sixnet, :connector_manifest_url, @manifest)

    refute NodeUpdate.current().manifest_url =~ Sixnet.Urls.base_url()
  end

  test "a floor above the latest version is not published, and reading it logs nothing" do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    Application.put_env(:sixnet, :connector_min_version, "0.2.0")

    assert capture_log(fn ->
             assert %{latest_version: "0.1.40", min_version: nil} = NodeUpdate.current()
           end) == ""

    assert NodeUpdate.unpublished_floor() == "0.2.0"
  end

  test "a floor with no latest version is not published" do
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert capture_log(fn ->
             assert %{latest_version: nil, min_version: nil} = NodeUpdate.current()
           end) == ""

    assert NodeUpdate.unpublished_floor() == "0.1.30"
  end

  test "a floor against a latest version that does not parse is not published" do
    Application.put_env(:sixnet, :connector_latest_version, "server-d6464ff07f5d")
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert capture_log(fn ->
             assert %{latest_version: "server-d6464ff07f5d", min_version: nil} =
                      NodeUpdate.current()
           end) == ""

    assert NodeUpdate.unpublished_floor() == "0.1.30"
  end

  test "a published floor, or none, is not an unpublished floor" do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    assert NodeUpdate.unpublished_floor() == nil

    Application.put_env(:sixnet, :connector_min_version, " ")
    assert NodeUpdate.unpublished_floor() == nil

    Application.put_env(:sixnet, :connector_min_version, "0.1.40")
    assert NodeUpdate.unpublished_floor() == nil
  end

  test "a floor is trimmed before it is compared and published" do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    Application.put_env(:sixnet, :connector_min_version, " 0.1.30\n")

    assert %{min_version: "0.1.30"} = NodeUpdate.current()
  end

  test "release names each built binary by platform with its sha256; current hashes no file",
       %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    File.write!(Path.join(dir, "connector-linux-amd64"), "ELF-ish")
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    expected = sha256("ELF-ish")

    assert NodeUpdate.checksums() == %{"linux/amd64" => expected}
    assert %{checksums: %{"linux/amd64" => ^expected}} = NodeUpdate.release()
    refute Map.has_key?(NodeUpdate.current(), :checksums)
  end

  test "binaries of another version than the advertised one are not named", %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.39\n")
    File.write!(Path.join(dir, "connector-linux-amd64"), "ELF-ish")
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")

    assert %{latest_version: "0.1.40", checksums: checksums} = NodeUpdate.release()
    assert checksums == %{}
  end

  test "a rebuilt binary is hashed again", %{dir: dir} do
    path = Path.join(dir, "connector-linux-amd64")
    File.write!(path, "ELF-ish")
    assert NodeUpdate.checksums() == %{"linux/amd64" => sha256("ELF-ish")}

    # A different size, so the {path, mtime, size} key moves even within one second.
    File.write!(path, "ELF-ish, rebuilt")
    assert NodeUpdate.checksums() == %{"linux/amd64" => sha256("ELF-ish, rebuilt")}
  end

  test "below_floor? is true only for a parsed version under a parsed floor" do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert NodeUpdate.below_floor?("0.1.29")
    refute NodeUpdate.below_floor?("0.1.30")
    refute NodeUpdate.below_floor?("server-d6464ff07f5d")
    refute NodeUpdate.below_floor?(nil)
  end

  defp sha256(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)
end
