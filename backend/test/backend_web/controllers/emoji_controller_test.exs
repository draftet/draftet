defmodule BackendWeb.EmojiControllerTest do
  use BackendWeb.ConnCase

  setup do
    storage_root =
      Application.fetch_env!(:backend, Backend.Files.Storage) |> Keyword.fetch!(:root)

    File.mkdir_p!(storage_root)
    :ok
  end

  test "members add emoji everyone in the workspace sees", %{conn: conn} do
    %{conn: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{conn: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    assert %{"emoji" => %{"id" => id, "name" => "ship_it", "fileAssetId" => file_id}} =
             member
             |> post(~p"/api/emojis", %{"name" => ":Ship_It:", "file" => upload()})
             |> json_response(201)

    assert %{"emojis" => [%{"id" => ^id}], "canAdd" => true} =
             owner |> get(~p"/api/emojis") |> json_response(200)

    # Its image is seen by everyone in the workspace, but not by others.
    assert owner |> get(~p"/api/files/#{file_id}") |> response(200)
    %{conn: stranger} = register_and_log_in_user(build_conn())
    assert stranger |> get(~p"/api/files/#{file_id}") |> json_response(403)
    assert %{"emojis" => []} = stranger |> get(~p"/api/emojis") |> json_response(200)

    assert %{"error" => "name is already taken"} =
             owner
             |> post(~p"/api/emojis", %{"name" => "ship_it", "file" => upload()})
             |> json_response(422)

    # The owner manages the workspace, so may delete the member's emoji.
    assert owner |> delete(~p"/api/emojis/#{id}") |> response(204)
    assert %{"emojis" => []} = owner |> get(~p"/api/emojis") |> json_response(200)
  end

  test "names are checked, and guests don't add emoji", %{conn: conn} do
    %{conn: owner, workspace: workspace} = register_and_log_in_user(conn)

    assert %{"error" => "name may only have lowercase letters, digits, _, - and +"} =
             owner
             |> post(~p"/api/emojis", %{"name" => "two words", "file" => upload()})
             |> json_response(422)

    %{conn: guest} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "guest"})

    assert guest
           |> post(~p"/api/emojis", %{"name" => "nope", "file" => upload()})
           |> json_response(403)
  end

  test "members delete only their own emoji", %{conn: conn} do
    %{conn: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{conn: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    %{"emoji" => %{"id" => id}} =
      owner
      |> post(~p"/api/emojis", %{"name" => "owner", "file" => upload()})
      |> json_response(201)

    assert member |> delete(~p"/api/emojis/#{id}") |> json_response(403)
  end

  defp upload do
    path = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}.png")
    File.write!(path, <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 0>>)
    on_exit(fn -> File.rm(path) end)
    %Plug.Upload{path: path, filename: "emoji.png", content_type: "image/png"}
  end
end
