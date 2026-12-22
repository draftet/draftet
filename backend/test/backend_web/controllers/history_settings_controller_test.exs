defmodule BackendWeb.HistorySettingsControllerTest do
  use BackendWeb.ConnCase

  test "owners read and change how much history the workspace keeps", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)

    assert %{
             "historyWindowDays" => 30,
             "defaults" => %{"historyWindowDays" => 30},
             "minimums" => %{"textHistoryWindowSeconds" => 300}
           } =
             conn
             |> get(~p"/api/workspaces/#{workspace.id}/history-settings")
             |> json_response(200)

    assert %{"historyWindowDays" => 7, "textStateMaxBytes" => 65_536} =
             conn
             |> patch(~p"/api/workspaces/#{workspace.id}/history-settings", %{
               historyWindowDays: 7
             })
             |> json_response(200)

    assert %{"errors" => %{"textHistoryWindowSeconds" => ["must be at least 300"]}} =
             conn
             |> patch(~p"/api/workspaces/#{workspace.id}/history-settings", %{
               textHistoryWindowSeconds: 10
             })
             |> json_response(422)

    # `null` goes back to the default.
    assert %{"historyWindowDays" => 30} =
             conn
             |> patch(~p"/api/workspaces/#{workspace.id}/history-settings", %{
               historyWindowDays: nil
             })
             |> json_response(200)
  end

  test "members can't change them", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn, %{role: "member"})

    assert conn
           |> patch(~p"/api/workspaces/#{workspace.id}/history-settings", %{historyWindowDays: 7})
           |> json_response(403)
  end
end
