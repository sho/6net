defmodule Sixnet.Overlay.NodeUpdate do
  @moduledoc """
  What every Connector should be running (master §2.5's `update` block).

  All three are an operator's settings. `latest_version` is the newest release
  nodes are told about (`:connector_latest_version`) and `manifest_url` is
  where that release's signed manifest is (`:connector_manifest_url`): any
  address the operator names, such as a file of a GitHub release. This service
  serves no manifest and does not vouch for one. A node believes a release
  because its manifest is signed by a key the node was built with, never
  because it was named here. With no `latest_version` set, no update is
  advertised: all three are `nil`.

  `min_version` is the floor (`:connector_min_version`), published only when
  it and the latest version both parse and the floor is not above it — a floor
  nobody can download to would take the fleet down, so any other floor
  publishes as `nil`. Reading it logs nothing; `NodeUpdate.Reconciler` raises
  the error for an unpublished floor once per pass (`unpublished_floor/0`).

  `release/0` adds the checksums of the binaries in `NodeRelease`'s directory,
  and only when that directory holds the release being advertised. A node
  takes a release's checksums from its signed manifest, not from these.
  `current/0` hashes no file, because the door asks it on every hello.

  Versions are semver. A version that does not parse is **unknown**: it is
  never below the floor and never refused, because today's stamp
  (`server-<sha>`) is one, and refusing the fleet for a format is not a floor.
  """

  alias Sixnet.Overlay.NodeRelease

  @type update :: %{
          latest_version: String.t() | nil,
          min_version: String.t() | nil,
          manifest_url: String.t() | nil
        }

  @type release :: %{
          latest_version: String.t() | nil,
          min_version: String.t() | nil,
          manifest_url: String.t() | nil,
          checksums: %{optional(String.t()) => String.t()}
        }

  @doc "The block the renderer publishes and the door checks against."
  @spec current() :: update()
  def current do
    latest = version()

    %{
      latest_version: latest,
      min_version: min_version(latest),
      manifest_url: manifest_url(latest)
    }
  end

  @doc """
  The update block plus each built binary's sha256, for the config document.

  The binaries on disk are named only when their `VERSION` is the advertised
  one. Checksums of some other build beside a version they do not belong to
  would be a lie.
  """
  @spec release() :: release()
  def release do
    update = current()

    checksums =
      if is_binary(update.latest_version) and
           NodeRelease.version() == {:ok, update.latest_version},
         do: checksums(),
         else: %{}

    Map.put(update, :checksums, checksums)
  end

  @doc "SHA-256, lower hex, of each built binary, by `os/arch`. Computed once per file version."
  @spec checksums() :: %{optional(String.t()) => String.t()}
  def checksums do
    for {os, arch} <- NodeRelease.platforms(),
        {:ok, path} <- [NodeRelease.binary_path(os, arch)],
        into: %{} do
      {"#{os}/#{arch}", checksum(path)}
    end
  end

  @doc """
  The operator's floor when it is set but not published, or `nil`.

  A set floor publishes as `nil` when it or the latest version does not parse,
  when no latest version is set, or when it is above the latest version. That
  is an operator's mistake the
  fleet cannot see, so `NodeUpdate.Reconciler` logs an error from this.
  """
  @spec unpublished_floor() :: String.t() | nil
  def unpublished_floor do
    case floor() do
      nil -> nil
      floor -> if publishable?(floor, version()), do: nil, else: floor
    end
  end

  @doc "Semver order of two versions, or `:unknown` when either does not parse."
  @spec compare(String.t() | nil, String.t() | nil) :: :lt | :eq | :gt | :unknown
  def compare(a, b) when is_binary(a) and is_binary(b) do
    with {:ok, va} <- Version.parse(a),
         {:ok, vb} <- Version.parse(b) do
      Version.compare(va, vb)
    else
      :error -> :unknown
    end
  end

  def compare(_a, _b), do: :unknown

  @doc "Is `version` under the published floor? Only a parsed version under a parsed floor is."
  @spec below_floor?(String.t() | nil) :: boolean()
  def below_floor?(version), do: compare(version, current().min_version) == :lt

  # The newest release an operator named; `nil` when they named none.
  defp version, do: setting(:connector_latest_version)

  defp min_version(latest) do
    case floor() do
      nil -> nil
      floor -> if publishable?(floor, latest), do: floor
    end
  end

  defp floor, do: setting(:connector_min_version)

  # An operator's setting, trimmed; `nil` when unset or blank.
  defp setting(key) do
    case Application.get_env(:sixnet, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _unset ->
        nil
    end
  end

  defp publishable?(floor, latest), do: compare(floor, latest) in [:lt, :eq]

  defp checksum(path) do
    %File.Stat{mtime: mtime, size: size} = File.stat!(path)
    key = {__MODULE__, path, mtime, size}

    case :persistent_term.get(key, nil) do
      nil ->
        digest =
          path
          |> File.stream!(1_048_576)
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()
          |> Base.encode16(case: :lower)

        :persistent_term.put(key, digest)
        digest

      digest ->
        digest
    end
  end

  # A manifest belongs to a release: with none advertised, none is named.
  defp manifest_url(nil), do: nil
  defp manifest_url(_latest), do: setting(:connector_manifest_url)
end
