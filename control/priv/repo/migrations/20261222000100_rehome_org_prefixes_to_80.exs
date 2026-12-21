defmodule Sixnet.Repo.Migrations.RehomeOrgPrefixesTo80 do
  @moduledoc """
  An organization held a whole `/64`, `fd06:6e7:0:<k>::/64`, and its slot in
  `overlay_prefixes` was `k`. It now holds the first `/80` of that `/64`, and
  its slot is `k * 65536` (`Sixnet.Overlay.Prefix`, "Organizations share a
  `/64`").

  No address changes: an address was the `/64` plus a host index in the last
  two hextets, with the fifth and sixth hextets zero, and that is what the
  `/80` plus the same host index renders.

  Slots from `0x8000` up do not fit the column once multiplied, and the
  statement fails on one rather than leaving the tables half moved. None was
  ever issued by an installation this has run on.
  """

  use Ecto.Migration

  def up do
    execute("UPDATE overlay_prefixes SET index = index * 65536 WHERE index < 65536")

    execute("""
    UPDATE networks SET overlay_prefix = set_masklen(overlay_prefix, 80)
    WHERE masklen(overlay_prefix) = 64
    """)
  end

  # Only while every organization is still the first /80 of its /64: once two
  # share a /64 there is no /64 to give either back.
  def down do
    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM overlay_prefixes WHERE index % 65536 <> 0) THEN
        RAISE EXCEPTION 'organizations share a /64; their prefixes cannot go back to /64';
      END IF;
    END
    $$
    """)

    execute("""
    UPDATE networks SET overlay_prefix = set_masklen(overlay_prefix, 64)
    WHERE masklen(overlay_prefix) = 80
    """)

    execute("UPDATE overlay_prefixes SET index = index / 65536 WHERE index >= 65536")
  end
end
