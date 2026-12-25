defmodule BackendWeb.ColorControllerTest do
  use BackendWeb.ConnCase

  defp add(conn, name, color, status \\ 200),
    do: conn |> post(~p"/api/colors", %{name: name, color: color}) |> json_response(status)

  defp names(%{"colors" => colors}), do: Enum.map(colors, & &1["name"])

  test "managers add, change, order and archive colors", %{conn: conn} do
    %{conn: conn, workspace: workspace} = register_and_log_in_user(conn)
    BackendWeb.Endpoint.subscribe("workspace:#{workspace.id}")

    assert %{"colors" => []} = conn |> get(~p"/api/colors") |> json_response(200)

    assert %{"colors" => [%{"id" => brand, "name" => "Brand", "color" => "#e11d48"}]} =
             add(conn, " Brand ", "#E11D48")

    # Everyone in the workspace gets the new palette.
    assert_receive %{event: "colors_changed", payload: %{colors: [%{name: "Brand"}]}}

    assert %{"colors" => [_, %{"id" => sea}]} = add(conn, "Sea", "#0e7490")

    assert %{"colors" => [%{"name" => "Company", "color" => "#be123c"}, _]} =
             conn
             |> patch(~p"/api/colors/#{brand}", %{name: "Company", color: "#be123c"})
             |> json_response(200)

    assert ["Sea", "Company"] =
             conn
             |> put(~p"/api/colors/order", %{ids: [sea, brand]})
             |> json_response(200)
             |> names()

    # Archived colors stay in the list: content that uses them still shows them.
    assert %{"colors" => [%{"archived" => true, "color" => "#0e7490"}, %{"archived" => false}]} =
             conn |> patch(~p"/api/colors/#{sea}", %{archived: true}) |> json_response(200)

    # Its name is free again, so it can't come back under it.
    add(conn, "sea", "#155e75")

    assert %{"error" => "name is already taken"} =
             conn |> patch(~p"/api/colors/#{sea}", %{archived: false}) |> json_response(422)

    assert %{"colors" => [%{"name" => "Old sea", "archived" => false} | _]} =
             conn
             |> patch(~p"/api/colors/#{sea}", %{name: "Old sea", archived: false})
             |> json_response(200)
  end

  test "colors are checked", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(conn)

    assert %{"error" => "color must be a color like #e11d48"} = add(conn, "Brand", "red", 422)
    assert %{"error" => "name can't be blank"} = add(conn, " ", "#e11d48", 422)

    add(conn, "Brand", "#e11d48")
    assert %{"error" => "name is already taken"} = add(conn, "brand", "#000000", 422)

    for n <- 2..20, do: add(conn, "Color #{n}", "#e11d48")

    assert %{"error" => "a workspace can have up to 20 colors"} =
             add(conn, "One more", "#e11d48", 422)

    assert conn |> patch(~p"/api/colors/nope", %{name: "x"}) |> json_response(404)
  end

  test "members see the palette but don't change it", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(conn, %{role: "member"})

    assert %{"colors" => []} = conn |> get(~p"/api/colors") |> json_response(200)
    add(conn, "Brand", "#e11d48", 403)
  end

  test "another workspace's colors are out of reach", %{conn: conn} do
    %{conn: other} = register_and_log_in_user(conn)
    %{"colors" => [%{"id" => id}]} = add(other, "Brand", "#e11d48")

    %{conn: conn} = register_and_log_in_user(build_conn())
    assert %{"colors" => []} = conn |> get(~p"/api/colors") |> json_response(200)
    assert conn |> patch(~p"/api/colors/#{id}", %{name: "Mine"}) |> json_response(404)
  end
end
