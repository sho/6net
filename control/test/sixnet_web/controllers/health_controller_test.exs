defmodule SixnetWeb.HealthControllerTest do
  use SixnetWeb.ConnCase, async: true

  test "answers 200 while the database answers", %{conn: conn} do
    assert conn |> get("/healthz") |> json_response(200) ==
             %{"status" => "ok", "settings" => "ok"}
  end
end
