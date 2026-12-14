defmodule Sixnet.Overlay.Traffic.CoverageBucket do
  @moduledoc """
  How many seconds of one bucket one reporter node said it was measuring — a
  minute (`bucket_seconds: 60`, kept seven days) or an hour (`3600`, kept
  thirteen months).

  It is what tells an idle link from a silent one (Architecture Manager
  ruling on the 6net traffic design): a bucket with no bytes reads 0 where
  the subject's reporter covered it and null — a gap — where nobody did.
  Keyed per reporter, not per peer and not per organization: a gateway
  covers every organization it serves in one row, and a reader scopes it to
  the nodes it already resolved inside its organization. Written only by
  `Sixnet.Overlay.Traffic.Store` for `Sixnet.Overlay.Traffic.Coverage`,
  which sends only newly covered seconds (A2); rows merge by adding.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Node

  schema "overlay_traffic_coverage" do
    field :bucket_start, :utc_datetime_usec
    field :bucket_seconds, :integer
    field :seconds_seen, :integer

    belongs_to :reporter_node, Node
  end
end
