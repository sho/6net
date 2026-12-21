defmodule SixnetAccounts.Repo.Migrations.RehomeOrgPrefixesTo80 do
  use Ecto.Migration

  # An organisation's network was a /64 and is now the first /80 inside it
  # (the control API's own migration moves its side). The prefix is kept here
  # as the text the control API answered with, so the text moves too. No
  # address changes.
  def up do
    execute("""
    UPDATE orgs SET prefix = regexp_replace(prefix, '::/64$', '::/80')
    WHERE prefix ~ '^fd06:6e7:0:[0-9a-f]{1,4}::/64$'
    """)
  end

  def down do
    execute("""
    UPDATE orgs SET prefix = regexp_replace(prefix, '::/80$', '::/64')
    WHERE prefix ~ '^fd06:6e7:0:[0-9a-f]{1,4}::/80$'
    """)
  end
end
