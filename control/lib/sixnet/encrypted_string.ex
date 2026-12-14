defmodule Sixnet.EncryptedString do
  @moduledoc "An Ecto type for a string encrypted with `Sixnet.Vault`."
  use Cloak.Ecto.Binary, vault: Sixnet.Vault
end
