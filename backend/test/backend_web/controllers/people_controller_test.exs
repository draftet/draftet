defmodule BackendWeb.PeopleControllerTest do
  use BackendWeb.ConnCase

  alias Backend.{Messages, Permissions, Repo}
  alias Backend.Permissions.Role

  test "members search the directory but guests only see contextual people", %{conn: conn} do
    %{user: owner, workspace: workspace} =
      register_and_log_in_user(build_conn(), %{name: "Owner", email: "people-owner@example.local"})

    %{conn: member_conn, user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        name: "Member",
        email: "people-member@example.local",
        role: "member"
      })

    %{conn: guest_conn, user: guest} =
      register_and_log_in_user(conn, %{
        workspace: workspace,
        name: "Guest",
        email: "people-guest@example.local",
        role: "guest"
      })

    %{user: unrelated} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        name: "Unrelated",
        email: "people-unrelated@example.local",
        role: "member"
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    viewer = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "viewer")

    assert {:ok, _binding} =
             Permissions.create_binding(owner, workspace, %{
               principalType: "user",
               principalId: guest.id,
               roleId: viewer.id,
               scopeType: "resource",
               scopeId: channel.id,
               appliesToChildren: true
             })

    {:ok, _message} = Messages.create_message(owner, channel.id, %{body: "hello"})

    member_people =
      member_conn
      |> get(~p"/api/workspaces/#{workspace.id}/people", %{resourceId: channel.id})
      |> json_response(200)
      |> Map.fetch!("people")

    assert Enum.any?(member_people, &(&1["id"] == unrelated.id))
    assert Enum.any?(member_people, &(&1["id"] == member.id))
    refute Enum.any?(member_people, &Map.has_key?(&1, "email"))

    guest_people =
      guest_conn
      |> get(~p"/api/workspaces/#{workspace.id}/people", %{resourceId: channel.id})
      |> json_response(200)
      |> Map.fetch!("people")

    assert MapSet.new(Enum.map(guest_people, & &1["id"])) == MapSet.new([owner.id, guest.id])
  end

  test "search never returns people who cannot view the resource", %{conn: conn} do
    %{conn: owner_conn, user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: guest} =
      register_and_log_in_user(build_conn(), %{
        workspace: workspace,
        name: "Hidden Guest",
        email: "hidden-guest@example.local",
        role: "guest"
      })

    {:ok, channel} = Messages.create_channel(owner, workspace.id)

    people =
      owner_conn
      |> get(~p"/api/workspaces/#{workspace.id}/people", %{
        resourceId: channel.id,
        query: "Hidden"
      })
      |> json_response(200)
      |> Map.fetch!("people")

    refute Enum.any?(people, &(&1["id"] == guest.id))
  end
end
