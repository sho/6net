defmodule Sixnet.Overlay.Kinds do
  @moduledoc """
  What each kind of service is: one table, and the questions asked of it.

  A kind is a word on a service (`Sixnet.Overlay.NodeService`), and it
  settles several things that are otherwise unrelated: who may declare the
  service, who reaches it once it is approved, and what its node is told about
  it. Every place that decides one of those reads the answer here, so a kind is
  described in one row and not in a list per question.

  ## The answers

    * `reach` says who reaches an approved service of the kind.
      * `:open`: the organization's gateway, by the platform's default; any
        node the organization grants a path to; any node its policy opens the
        port to.
      * `:owner`: as `:open`, except the gateway, which is never given a path.
      * `:gateway`: the gateway of the service's own organization and nobody
        else. No path is granted to another node, and policy does not open the
        port.
    * `carry` says what the node's connector may do with it. `:socket`: the
      node's own document marks the entry `"forwardable": true`, and the
      connector may hand connections to a local socket. `:none`: no mark.
    * `owners` are the owners of a node who may declare the kind on it: a
      `:machine`, a `:user` (a person's own device) or a `:runtime` (a case
      runtime). In one organization a node has exactly one owner.
    * `heartbeat` are the owners whose node may claim the kind in its own
      heartbeat, which is narrower: the rest is declared through the control
      plane by somebody with a credential of their own.
    * `placed_by` is `:server` for a kind no client declares, which is also
      never turned into another kind.
    * `forwards` is whether a service of the kind may name a destination
      elsewhere on its node's own network.
    * `port` is the kind's one port, where it has one.

  ## A word this release does not know

  A service's kind is stored as a word, and a later release may write a word
  this one has no row for. Such a service loads and folds, as a string where a
  known kind is an atom (`from_word/1`), and gets the closed answer to every
  question: `reach/1` is `:closed`, so no path to it is derived, granted,
  opened by policy or rendered, not even the gateway's, and not by a rule
  that names the gateway as its source; a path that stands to it is not an
  open one and no Allow opens its port; nothing is carried; nobody may declare
  it and it is never turned into another kind. Nothing in this release writes
  one.

  That holds for what is rendered from now on. A World stored before this
  release ran is as the release that stored it wrote it, until its node is
  rendered again: `Sixnet.Release.rerender/0` follows a rollback.

  The atom is also the mark of a kind the control plane itself defines: a
  clause that matches `kind: :desk` can never match a word that arrived as
  data.
  """

  @type known ::
          :db | :preview | :egress | :api | :gateway | :ssh | :desk | :vmrunner | :site_runtime
  @type kind :: known() | String.t()
  @type owner :: :machine | :user | :runtime
  @type reach :: :open | :owner | :gateway | :closed

  @owners [:runtime, :machine, :user]

  # `vmrunner` is in nobody's `heartbeat` although a server's heartbeat does
  # declare a runner's door: that one is decided by where the runner is
  # registered, not by who owns the node (`Sixnet.Overlay.Services`).
  # `site_runtime` has no owner: `Sixnet.Overlay.Services.place_site_runtime/2`
  # is its only writer.
  @table [
    db: %{
      reach: :open,
      carry: :none,
      owners: [:machine],
      heartbeat: [:machine],
      placed_by: :client,
      forwards: true,
      port: nil
    },
    preview: %{
      reach: :open,
      carry: :none,
      owners: [:runtime],
      heartbeat: [:runtime],
      placed_by: :client,
      forwards: true,
      port: nil
    },
    egress: %{
      reach: :open,
      carry: :none,
      owners: [:machine],
      heartbeat: [:machine],
      placed_by: :client,
      forwards: false,
      port: nil
    },
    api: %{
      reach: :open,
      carry: :none,
      owners: [:runtime, :machine, :user],
      heartbeat: [:runtime, :machine, :user],
      placed_by: :client,
      forwards: false,
      port: nil
    },
    gateway: %{
      reach: :open,
      carry: :none,
      owners: [:machine],
      heartbeat: [],
      placed_by: :server,
      forwards: false,
      port: nil
    },
    ssh: %{
      reach: :owner,
      carry: :none,
      owners: [:machine, :user],
      heartbeat: [],
      placed_by: :client,
      forwards: false,
      port: nil
    },
    desk: %{
      reach: :owner,
      carry: :none,
      owners: [:machine, :user],
      heartbeat: [],
      placed_by: :client,
      forwards: false,
      port: nil
    },
    vmrunner: %{
      reach: :gateway,
      carry: :socket,
      owners: [:machine],
      heartbeat: [],
      placed_by: :server,
      forwards: false,
      port: nil
    },
    site_runtime: %{
      reach: :gateway,
      carry: :socket,
      owners: [],
      heartbeat: [],
      placed_by: :server,
      forwards: false,
      port: 7471
    }
  ]

  @names Keyword.keys(@table)
  @by_word Map.new(@names, &{Atom.to_string(&1), &1})

  @doc "The table itself, a row per kind in the order the kinds are listed."
  @spec table() :: keyword(map())
  def table, do: @table

  @doc "Every kind the control plane defines, in order."
  @spec names() :: [known()]
  def names, do: @names

  @doc "The owners a node may have, as `owners` and `heartbeat` name them."
  @spec owners() :: [owner()]
  def owners, do: @owners

  @doc "The kind a word off the wire names, or `:error` for any other word."
  @spec fetch(term()) :: {:ok, known()} | :error
  def fetch(word) when is_binary(word), do: Map.fetch(@by_word, word)
  def fetch(_not_a_word), do: :error

  @doc """
  A stored word as the kind it is: the atom of a kind in the table, and the
  word itself for any other, which is a kind a later release wrote.
  """
  @spec from_word(String.t()) :: kind()
  def from_word(word) when is_binary(word), do: Map.get(@by_word, word, word)

  @doc "A kind as the word that is stored and sent."
  @spec to_word(kind()) :: String.t()
  def to_word(kind) when kind in @names, do: Atom.to_string(kind)
  def to_word(word) when is_binary(word), do: word

  @doc "Whether this is a kind in the table."
  @spec known?(term()) :: boolean()
  def known?(kind), do: kind in @names

  @doc """
  Who reaches an approved service of this kind; `:closed`, nobody, for a kind
  with no row. Takes a kind or anything that has one.
  """
  @spec reach(kind() | %{kind: kind()}) :: reach()
  def reach(%{kind: kind}), do: reach(kind)
  def reach(kind), do: answer(kind, :reach, :closed)

  @doc "Whether the organization's gateway is given a path to this kind."
  @spec for_gateway?(kind() | %{kind: kind()}) :: boolean()
  def for_gateway?(kind), do: reach(kind) in [:open, :gateway]

  @doc """
  Whether a node other than the gateway may be given a path to this kind, by
  a grant or by policy.
  """
  @spec for_others?(kind() | %{kind: kind()}) :: boolean()
  def for_others?(kind), do: reach(kind) in [:open, :owner]

  @doc "Whether the node's connector may hand this kind to a local socket."
  @spec forwardable?(kind() | %{kind: kind()}) :: boolean()
  def forwardable?(%{kind: kind}), do: forwardable?(kind)
  def forwardable?(kind), do: answer(kind, :carry, :none) == :socket

  @doc "Whether a service of this kind may name a destination."
  @spec forwards?(kind()) :: boolean()
  def forwards?(kind), do: answer(kind, :forwards, false)

  @doc "The kinds this owner may declare on their node."
  @spec declared_by(owner()) :: [known()]
  def declared_by(owner) when owner in @owners, do: having(:owners, owner)

  @doc "The kinds this owner's node may claim in its own heartbeat."
  @spec heartbeat(owner()) :: [known()]
  def heartbeat(owner) when owner in @owners, do: having(:heartbeat, owner)

  @doc "The kinds no client declares."
  @spec server_placed() :: [known()]
  def server_placed, do: for({kind, %{placed_by: :server}} <- @table, do: kind)

  @doc """
  Whether a withdrawn service of this kind may be entered again as another:
  only a kind in the table that a client declares.
  """
  @spec rekindable?(kind()) :: boolean()
  def rekindable?(kind), do: answer(kind, :placed_by, :server) == :client

  @doc "The kinds the gateway is given a path to, for a query."
  @spec for_gateway() :: [known()]
  def for_gateway, do: Enum.filter(@names, &for_gateway?/1)

  @doc "The kind's one port, or nil."
  @spec port(known()) :: pos_integer() | nil
  def port(kind) when kind in @names, do: @table[kind].port

  defp answer(kind, question, _closed) when kind in @names, do: Map.fetch!(@table[kind], question)
  defp answer(_unknown, _question, closed), do: closed

  defp having(question, owner),
    do: for({kind, row} <- @table, owner in Map.fetch!(row, question), do: kind)

  defmodule Type do
    @moduledoc """
    A service's kind as a column: the word, loaded as
    `Sixnet.Overlay.Kinds.from_word/1` reads it. A word with no row in the
    table loads as itself, so a service a later release wrote is still a
    service here.
    """

    use Ecto.Type

    alias Sixnet.Overlay.Kinds

    @impl true
    def type, do: :string

    @impl true
    def cast(kind) when is_atom(kind),
      do: if(Kinds.known?(kind), do: {:ok, kind}, else: :error)

    def cast(word) when is_binary(word) and word != "", do: {:ok, Kinds.from_word(word)}
    def cast(_other), do: :error

    @impl true
    def load(word) when is_binary(word), do: {:ok, Kinds.from_word(word)}
    def load(_other), do: :error

    @impl true
    def dump(kind) when is_atom(kind),
      do: if(Kinds.known?(kind), do: {:ok, Atom.to_string(kind)}, else: :error)

    def dump(word) when is_binary(word), do: {:ok, word}
    def dump(_other), do: :error
  end
end
