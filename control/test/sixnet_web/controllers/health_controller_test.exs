defmodule SixnetWeb.HealthControllerTest do
  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers, only: [without_database: 1]

  test "answers 200 while the database answers", %{conn: conn} do
    assert conn |> get("/healthz") |> json_response(200) ==
             %{"status" => "ok", "settings" => "ok"}
  end

  test "answers 503 while the database does not, and says the same of the settings",
       %{conn: conn} do
    assert without_database(fn -> conn |> get("/healthz") |> json_response(503) end) ==
             %{"status" => "unavailable", "settings" => "ok"}
  end
end
