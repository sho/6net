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
    end)

    %{dir: dir}
  end

  test "compare is semver when both parse and :unknown otherwise" do
    assert NodeUpdate.compare("0.1.2", "0.1.10") == :lt
    assert NodeUpdate.compare("0.2.0", "0.1.10") == :gt
    assert NodeUpdate.compare("0.1.0+abc", "0.1.0+def") == :eq
    assert NodeUpdate.compare("server-d6464ff07f5d", "0.1.0") == :unknown
    assert NodeUpdate.compare(nil, "0.1.0") == :unknown
    assert NodeUpdate.compare("0.1.0", "") == :unknown
  end

  test "current publishes the shipped version, the settings floor and the manifest url", %{
    dir: dir
  } do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert %{latest_version: "0.1.40", min_version: "0.1.30", manifest_url: url} =
             NodeUpdate.current()

    assert String.ends_with?(url, "/downloads/connector/manifest")
  end

  test "no VERSION on disk is nil, not a crash, and an empty floor is nil" do
    assert %{latest_version: nil, min_version: nil} = NodeUpdate.current()
  end

  test "a floor above the shipped version is not published, and reading it logs nothing", %{
    dir: dir
  } do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    Application.put_env(:sixnet, :connector_min_version, "0.2.0")

    assert capture_log(fn ->
             assert %{latest_version: "0.1.40", min_version: nil} = NodeUpdate.current()
           end) == ""

    assert NodeUpdate.unpublished_floor() == "0.2.0"
  end

  test "a floor with no shipped release is not published" do
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert capture_log(fn ->
             assert %{latest_version: nil, min_version: nil} = NodeUpdate.current()
           end) == ""

    assert NodeUpdate.unpublished_floor() == "0.1.30"
  end

  test "a floor against an unparseable shipped stamp is not published", %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "server-d6464ff07f5d\n")
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert capture_log(fn ->
             assert %{latest_version: "server-d6464ff07f5d", min_version: nil} =
                      NodeUpdate.current()
           end) == ""

    assert NodeUpdate.unpublished_floor() == "0.1.30"
  end

  test "a published floor, or none, is not an unpublished floor", %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    assert NodeUpdate.unpublished_floor() == nil

    Application.put_env(:sixnet, :connector_min_version, " ")
    assert NodeUpdate.unpublished_floor() == nil

    Application.put_env(:sixnet, :connector_min_version, "0.1.40")
    assert NodeUpdate.unpublished_floor() == nil
  end

  test "a floor is trimmed before it is compared and published", %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    Application.put_env(:sixnet, :connector_min_version, " 0.1.30\n")

    assert %{min_version: "0.1.30"} = NodeUpdate.current()
  end

  test "release names each built binary by platform with its sha256; current hashes no file",
       %{dir: dir} do
    File.write!(Path.join(dir, "connector-linux-amd64"), "ELF-ish")
    expected = sha256("ELF-ish")

    assert NodeUpdate.checksums() == %{"linux/amd64" => expected}
    assert %{checksums: %{"linux/amd64" => ^expected}} = NodeUpdate.release()
    refute Map.has_key?(NodeUpdate.current(), :checksums)
  end

  test "a rebuilt binary is hashed again", %{dir: dir} do
    path = Path.join(dir, "connector-linux-amd64")
    File.write!(path, "ELF-ish")
    assert NodeUpdate.checksums() == %{"linux/amd64" => sha256("ELF-ish")}

    # A different size, so the {path, mtime, size} key moves even within one second.
    File.write!(path, "ELF-ish, rebuilt")
    assert NodeUpdate.checksums() == %{"linux/amd64" => sha256("ELF-ish, rebuilt")}
  end

  test "below_floor? is true only for a parsed version under a parsed floor", %{dir: dir} do
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    Application.put_env(:sixnet, :connector_min_version, "0.1.30")

    assert NodeUpdate.below_floor?("0.1.29")
    refute NodeUpdate.below_floor?("0.1.30")
    refute NodeUpdate.below_floor?("server-d6464ff07f5d")
    refute NodeUpdate.below_floor?(nil)
  end

  defp sha256(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)
end
