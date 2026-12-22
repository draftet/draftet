defmodule BackendWeb.ThemeControllerTest do
  use BackendWeb.ConnCase

  @midnight %{
    "kind" => "custom",
    "background" => "#141625",
    "accent" => "#c7c1f6",
    "contrast" => 30
  }

  test "owners set the workspace's theme, users override it", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    assert %{"workspace" => nil, "user" => nil} =
             conn |> get(~p"/api/theme") |> json_response(200)

    assert %{"workspace" => @midnight, "user" => nil} =
             conn
             |> put(~p"/api/workspaces/#{workspace.id}/theme", %{
               theme: %{@midnight | "accent" => "#C7C1F6"}
             })
             |> json_response(200)

    assert %{"workspace" => @midnight, "user" => %{"kind" => "system"}} =
             conn
             |> put(~p"/api/theme", %{theme: %{kind: "system"}})
             |> json_response(200)

    # `null` follows the workspace again.
    assert %{"user" => nil} = conn |> put(~p"/api/theme", %{theme: nil}) |> json_response(200)
  end

  test "themes are checked", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(conn)

    assert %{"error" => "background must be a color like #1a1b26"} =
             conn
             |> put(~p"/api/theme", %{theme: %{@midnight | "background" => "red"}})
             |> json_response(422)

    assert %{"error" => "contrast must be 0 to 100"} =
             conn
             |> put(~p"/api/theme", %{theme: %{@midnight | "contrast" => 101}})
             |> json_response(422)
  end

  test "members set their own theme but not the workspace's", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn, %{role: "member"})

    assert conn
           |> put(~p"/api/workspaces/#{workspace.id}/theme", %{theme: @midnight})
           |> json_response(403)

    assert %{"user" => @midnight} =
             conn |> put(~p"/api/theme", %{theme: @midnight}) |> json_response(200)
  end
end
