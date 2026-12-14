defmodule Sixnet.Encrypted.Map do
  @moduledoc "An Ecto type for a map encrypted with `Sixnet.Vault`."
  use Cloak.Ecto.Map, vault: Sixnet.Vault
end
