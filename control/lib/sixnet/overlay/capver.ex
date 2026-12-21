defmodule Sixnet.Overlay.Capver do
  @moduledoc """
  `node_capver` — the version of everything the node and the mothership say to
  each other that is not Tailscale.

  Two versions travel on the wire and they are kept separate on purpose
  (design §15):

    * the **transport** capver is `tailcfg`'s own, plumbing between our binary
      and our head. It moves only when we move the pinned pair;
    * **`node_capver`** is this one: enrollment and exchange, the config
      document, the node `api`, the egress admit call, status. One monotonic
      integer, additive-only within a version. A removal or a semantic change
      is a bump; a floor raise is a dated decision taken after the fleet is
      above it. Never branch.

  Every node → Sixnet request carries `X-Node-Capver` (master plan §2.1) and
  Sixnet refuses anything below `floor/0`. The register of what each version
  means is `protocol/capvers.md`.
  """

  # 2: an organization is a /80, and several share a /64. A client on 1 takes
  # a /64 for an organization, so it picks the wrong source address, or
  # refuses its config document outright, as soon as a node is in two
  # organizations of one /64. The floor moved with it: there is no serving
  # both.
  @current 2
  @floor 2

  @doc "The `node_capver` this deploy speaks."
  @spec current() :: pos_integer()
  def current, do: @current

  @doc """
  The lowest `node_capver` this deploy accepts.

  Raising it is a dated decision, taken after the fleet is above it — a server
  Connector on a customer's machine lags while the mothership deploys many
  times a day, which is the whole reason this number exists.
  """
  @spec floor() :: pos_integer()
  def floor, do: @floor

  @doc """
  Reads the `X-Node-Capver` header value.

  A missing or non-integer header is refused rather than defaulted: a node that
  cannot say which version it speaks is a node we cannot render for.

  It **reads**; `admit/1` judges. A zero parses and is then refused as below
  the floor, which is what a node needs to hear — "upgrade" rather than "your
  header is broken". A negative number is not a version at any floor and stays
  malformed.
  """
  @spec parse(String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, {:capver_malformed, term()}}
  def parse(value) when is_binary(value) do
    case Integer.parse(value) do
      {capver, ""} when capver >= 0 -> {:ok, capver}
      _other -> {:error, {:capver_malformed, value}}
    end
  end

  def parse(value), do: {:error, {:capver_malformed, value}}

  @doc "Admits a declared capver, or says by how much it is short."
  @spec admit(integer()) :: :ok | {:error, {:capver_below_floor, map()}}
  def admit(declared) when is_integer(declared) and declared >= @floor, do: :ok

  def admit(declared) when is_integer(declared),
    do: {:error, {:capver_below_floor, %{declared: declared, floor: @floor}}}
end
