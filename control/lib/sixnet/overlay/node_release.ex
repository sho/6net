defmodule Sixnet.Overlay.NodeRelease do
  @moduledoc """
  The built Connector binaries this deployment can hand out.

  The Docker build writes the server connector and its `priv/node/VERSION`
  stamp; the release image carries both. `bin/node-build` builds local binaries.
  Nothing here builds anything — it answers "what is on disk, and what version is it".

  The platform pair is checked against a closed list, so no request can name a
  path. That is the whole of the security story: the directory holds nothing
  but binaries meant to be public.
  """

  @oses ~w(linux darwin)
  @arches ~w(amd64 arm64)

  @doc "The platform pairs a request may name."
  def platforms, do: for(os <- @oses, arch <- @arches, do: {os, arch})

  @doc """
  The path of the built binary for `os`/`arch`, if it exists.
  """
  @spec binary_path(String.t(), String.t()) :: {:ok, Path.t()} | {:error, :not_found}
  def binary_path(os, arch) when os in @oses and arch in @arches do
    path = Path.join(dir(), "connector-#{os}-#{arch}")

    if File.regular?(path), do: {:ok, path}, else: {:error, :not_found}
  end

  def binary_path(_os, _arch), do: {:error, :not_found}

  @doc "The version string the image build stamped, if any."
  @spec version() :: {:ok, String.t()} | {:error, :not_found}
  def version do
    path = Path.join(dir(), "VERSION")

    if File.regular?(path) do
      {:ok, path |> File.read!() |> String.trim()}
    else
      {:error, :not_found}
    end
  end

  defp dir do
    Application.get_env(:sixnet, :node_release_dir) ||
      Application.app_dir(:sixnet, "priv/node")
  end
end
