defmodule BackendWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use BackendWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint BackendWeb.Endpoint

      use BackendWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import BackendWeb.ConnCase
    end
  end

  setup tags do
    Backend.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Makes an editing request (`BackendWeb.EditingRequests`) as the user `conn` is logged in as,
  the payload going through JSON as it would from a client. The answer is set on `conn` as an
  HTTP response would be, so `json_response/2` reads it.
  """
  def request(conn, event, payload) do
    token =
      case Plug.Conn.get_req_header(conn, "authorization") do
        ["Bearer " <> token] -> token
        _none -> nil
      end

    payload = payload |> Jason.encode!() |> Jason.decode!()

    {status, body} =
      case BackendWeb.EditingRequests.run(event, payload, token) do
        {:ok, body} -> {200, body}
        {:error, status, body} -> {status, body}
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  def register_and_log_in_user(conn, attrs \\ %{}) do
    alias Backend.Accounts

    user_attrs = %{
      name: Map.get(attrs, :name, "Test User"),
      email: Map.get(attrs, :email, "user-#{System.unique_integer()}@example.local"),
      password: Map.get(attrs, :password, "very-secure-password"),
      account_type: Map.get(attrs, :role, "owner")
    }

    {user, workspace, identity} =
      case Map.fetch(attrs, :workspace) do
        {:ok, workspace} ->
          Backend.Permissions.ensure_bootstrapped!(workspace)
          {:ok, {user, identity}} = Accounts.register_workspace_user(workspace, user_attrs)
          {user, workspace, identity}

        :error ->
          workspace = Backend.Workspaces.create_workspace!(%{name: "Test Workspace"})
          {:ok, {user, identity}} = Accounts.register_workspace_user(workspace, user_attrs)

          {user, workspace, identity}
      end

    token = Accounts.generate_workspace_session(user, identity.id)
    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")

    %{conn: conn, user: user, token: token, workspace: workspace}
  end
end
