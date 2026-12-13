defmodule SixnetWeb.Router do
  use SixnetWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/api", SixnetWeb do
    pipe_through :api
  end
end
