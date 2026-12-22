defmodule BackendWeb.WorkspaceAuthControllerTest do
  use BackendWeb.ConnCase

  alias Backend.Accounts

  test "POST /api/auth/register creates a workspace account and returns a workspace-bound token",
       %{conn: conn} do
    conn =
      post(conn, ~p"/api/auth/register", %{
        workspaceName: "Acme",
        name: "Registered User",
        email: "registered@example.local",
        password: "very-secure-password"
      })

    assert %{
             "status" => "ok",
             "token" => token,
             "workspaceUser" => %{
               "id" => workspace_user_id,
               "workspaceId" => workspace_id,
               "email" => "registered@example.local",
               "accountType" => "owner"
             },
             "workspace" => %{"id" => response_workspace_id, "slug" => slug}
           } = json_response(conn, 200)

    assert is_binary(token)
    assert is_binary(slug)
    assert response_workspace_id == workspace_id
    assert Accounts.get_workspace_user_by_session_token(token).id == workspace_user_id
  end

  test "the same email authenticates independently in different workspaces", %{conn: conn} do
    {:ok, {first_user, first_workspace, first_identity, _first_root}} =
      Accounts.register_workspace(%{
        workspace_name: "First",
        name: "First Identity",
        email: "same@example.local",
        password: "first-secure-password"
      })

    {:ok, {_second_user, second_workspace, _second_identity, _second_root}} =
      Accounts.register_workspace(%{
        workspace_name: "Second",
        name: "Second Identity",
        email: "same@example.local",
        password: "second-secure-password"
      })

    assert {authenticated, ^first_identity} =
             Accounts.authenticate(
               first_workspace.slug,
               "same@example.local",
               "first-secure-password"
             )

    assert authenticated.id == first_user.id

    assert Accounts.authenticate(
             second_workspace.slug,
             "same@example.local",
             "first-secure-password"
           ) == nil

    conn =
      post(conn, ~p"/api/auth/login", %{
        workspace: second_workspace.slug,
        email: "same@example.local",
        password: "second-secure-password"
      })

    assert %{"status" => "ok", "token" => token, "workspace" => %{"id" => second_id}} =
             json_response(conn, 200)

    assert second_id == second_workspace.id
    assert Accounts.get_workspace_user_by_session_token(token).workspace_id == second_workspace.id
  end

  test "POST /api/auth/login requires a workspace", %{conn: conn} do
    conn =
      post(conn, ~p"/api/auth/login", %{
        email: "user@example.local",
        password: "very-secure-password"
      })

    assert %{"status" => "error", "error" => "workspace, email and password are required"} =
             json_response(conn, 422)
  end

  test "GET /api/auth/me requires authentication", %{conn: conn} do
    conn = get(conn, ~p"/api/auth/me")
    assert %{"status" => "error"} = json_response(conn, 401)
  end

  test "GET /api/auth/me returns the current workspace account", %{conn: conn} do
    %{conn: conn, user: user, workspace: workspace} = register_and_log_in_user(conn)

    conn = get(conn, ~p"/api/auth/me")

    assert %{
             "status" => "ok",
             "workspaceUser" => %{"id" => id, "workspaceId" => workspace_id}
           } = json_response(conn, 200)

    assert id == user.id
    assert workspace_id == workspace.id
  end

  describe "workspace registration policy" do
    setup do
      prev = Application.get_env(:backend, :workspace_registration)

      on_exit(fn ->
        Application.put_env(:backend, :workspace_registration, prev)
      end)

      :ok
    end

    test "first_only allows creating the first workspace, then closes web registration", %{
      conn: conn
    } do
      Backend.Repo.delete_all(Backend.Workspaces.Workspace)
      Application.put_env(:backend, :workspace_registration, :first_only)

      initial = get(conn, ~p"/api/auth/config") |> json_response(200)
      assert initial == %{"registrationAllowed" => true, "setupRequired" => true}

      first =
        conn
        |> recycle()
        |> post(~p"/api/auth/register", %{
          workspaceName: "First Home",
          workspaceSlug: "first-home",
          name: "Owner",
          email: "owner@example.local",
          password: "very-secure-password"
        })
        |> json_response(200)

      assert first["workspace"]["slug"] == "first-home"

      after_first = conn |> recycle() |> get(~p"/api/auth/config") |> json_response(200)
      assert after_first == %{"registrationAllowed" => false, "setupRequired" => false}

      second =
        conn
        |> recycle()
        |> post(~p"/api/auth/register", %{
          workspaceName: "Second Home",
          workspaceSlug: "second-home",
          name: "Stranger",
          email: "stranger@example.local",
          password: "very-secure-password"
        })
        |> json_response(403)

      assert second["error"] == "workspace registration is disabled"
    end

    test "closed blocks web registration while Backend.Release.create_workspace still works", %{
      conn: conn
    } do
      Application.put_env(:backend, :workspace_registration, :closed)

      cfg = get(conn, ~p"/api/auth/config") |> json_response(200)
      assert cfg == %{"registrationAllowed" => false, "setupRequired" => false}

      blocked =
        conn
        |> recycle()
        |> post(~p"/api/auth/register", %{
          workspaceName: "Blocked",
          name: "Stranger",
          email: "stranger@example.local",
          password: "very-secure-password"
        })
        |> json_response(403)

      assert blocked["error"] == "workspace registration is disabled"

      assert {:ok, workspace} =
               Backend.Release.create_workspace(%{
                 workspace_name: "CLI Created",
                 workspace_slug: "cli-created",
                 name: "Admin",
                 email: "admin@example.local",
                 password: "very-secure-password"
               })

      assert workspace.slug == "cli-created"
    end
  end
end
