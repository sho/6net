defmodule SixnetWeb.Plugs.ServiceKindsEnabled do
  @moduledoc """
  Lets a call through to a tenant's own kinds of service only where a
  deployment has turned them on (`Sixnet.Overlay.ServiceKinds.enabled?/0`).

  Where they are off, the paths are not there: the call is answered as any
  path the router does not know, by the same exception, so the answer is the
  same to the byte. It comes first in its pipeline, before the credential is
  read or the content type asked, as no route at all would.
  """

  @behaviour Plug

  alias Sixnet.Overlay.ServiceKinds

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if ServiceKinds.enabled?(),
      do: conn,
      else: raise(Phoenix.Router.NoRouteError, conn: conn, router: SixnetWeb.Router)
  end
end
