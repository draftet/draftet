defmodule BackendWeb.PermissionControllerTest do
  use BackendWeb.ConnCase

  import Ecto.Query

  alias Backend.{Accounts, Blocks, Permissions, Repo, Sidebar}
  alias Backend.Accounts.WorkspaceUser
  alias Backend.Blocks.Block
  alias Backend.Events.Event

  setup %{conn: conn} do
    %{conn: conn, user: owner, workspace: workspace} = register_and_log_in_user(conn)
    root = Blocks.create_root_page!(workspace, owner, "Root")
    %{conn: conn, owner: owner, workspace: workspace, root: root}
  end

  test "owner can inspect and edit the seeded roles", context do
    response =
      context.conn
      |> get(~p"/api/permissions/#{context.workspace.id}")
      |> json_response(200)

    assert length(response["roles"]) == 3
    assert Enum.any?(response["spaces"], &(&1["name"] == "General" and &1["kind"] == "shared"))
    viewer = Enum.find(response["roles"], &(&1["seedKey"] == "viewer"))

    updated =
      context.conn
      |> recycle()
      |> patch(~p"/api/permissions/#{context.workspace.id}/roles/#{viewer["id"]}", %{
        name: "Reader",
        capabilities: ["view", "comment"]
      })
      |> json_response(201)

    assert updated["role"]["name"] == "Reader"
    assert Enum.sort(updated["role"]["capabilities"]) == ["comment", "view"]

    assert Repo.exists?(
             from event in Event,
               where:
                 event.workspace_id == ^context.workspace.id and event.type == "role.updated" and
                   event.subject_id == ^viewer["id"]
           )
  end

  test "workspace settings exposes Space and role configuration without audit data", context do
    response =
      context.conn
      |> get(~p"/api/permissions/#{context.workspace.id}/settings")
      |> json_response(200)

    assert response["canManageSpaces"]
    assert response["canManageRoles"]
    assert response["canManageGroups"]
    assert response["canInviteMembers"]
    assert response["canManageMembers"]
    assert length(response["spaces"]) == 1
    assert length(response["roles"]) == 3
    assert "share_resource" in response["capabilities"]
    refute Map.has_key?(response, "audit")
    assert [%{"personalContent" => %{"rootCount" => 0}}] = response["members"]
    assert is_list(response["bindings"])
  end

  test "workspace settings includes visible agents, apps, and workspace bindings while hiding private or deleted ones",
       context do
    {:ok, visible_agent} = Backend.Agents.create_agent(context.owner, "Workspace Bot")
    {:ok, deleted_agent} = Backend.Agents.create_agent(context.owner, "Deleted Bot")

    Repo.update_all(
      from(b in Block, where: b.id == ^deleted_agent.block_id),
      set: [alive: false]
    )

    %{user: other_member} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        email: "private-agent-owner@example.local",
        role: "member"
      })

    {:ok, private_agent} =
      Backend.Agents.create_agent(other_member, "Private Bot", access_mode: "owner_read")

    app_block = Blocks.create_child!(context.root, context.owner, %{type: :app, text: "Ops App"})
    app = Backend.Apps.get_app_record!(context.workspace.id, app_block.id)

    viewer = Permissions.list_roles(context.workspace.id) |> Enum.find(&(&1.seed_key == "viewer"))

    {:ok, workspace_binding} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => other_member.id,
        "roleId" => viewer.id,
        "scopeType" => "workspace",
        "scopeId" => context.workspace.id
      })

    response =
      context.conn
      |> get(~p"/api/permissions/#{context.workspace.id}/settings")
      |> json_response(200)

    members_by_id = Map.new(response["members"], &{&1["userId"], &1})

    agent_entry = members_by_id[visible_agent.id]
    assert agent_entry["accountType"] == "agent"
    assert agent_entry["blockId"] == visible_agent.block_id
    assert agent_entry["agentAccessMode"] == visible_agent.access_mode
    assert agent_entry["agentConnected"] == false

    refute Map.has_key?(members_by_id, deleted_agent.id)
    refute Map.has_key?(members_by_id, private_agent.id)

    app_entry = members_by_id[app.id]
    assert app_entry["accountType"] == "app"
    assert app_entry["blockId"] == app.block_id
    assert app_entry["appNetworkMode"] == app.network_mode

    assert Enum.any?(
             response["bindings"],
             &(&1["id"] == workspace_binding.id and &1["scopeType"] == "workspace")
           )
  end

  test "workspace settings can manage groups and their members", context do
    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        email: "group-settings-member@example.local",
        role: "member"
      })

    created =
      context.conn
      |> post(~p"/api/permissions/#{context.workspace.id}/groups", %{
        name: "Design",
        description: "Product designers"
      })
      |> json_response(201)

    group_id = created["group"]["id"]

    context.conn
    |> recycle()
    |> post(~p"/api/permissions/#{context.workspace.id}/groups/#{group_id}/members", %{
      userId: member.id
    })
    |> json_response(201)

    settings =
      context.conn
      |> recycle()
      |> get(~p"/api/permissions/#{context.workspace.id}/settings")
      |> json_response(200)

    group = Enum.find(settings["groups"], &(&1["id"] == group_id))
    assert group["name"] == "Design"
    assert group["memberIds"] == [member.id]

    context.conn
    |> recycle()
    |> delete(
      ~p"/api/permissions/#{context.workspace.id}/groups/#{group_id}/members/#{member.id}"
    )
    |> response(204)

    context.conn
    |> recycle()
    |> delete(~p"/api/permissions/#{context.workspace.id}/groups/#{group_id}")
    |> response(204)
  end

  test "ordinary members cannot read workspace permission administration", context do
    %{conn: member_conn} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        email: "permission-api-member@example.local",
        role: "member"
      })

    response =
      member_conn
      |> get(~p"/api/permissions/#{context.workspace.id}")
      |> json_response(403)

    assert response["error"] == "forbidden"
  end

  test "resource administration moves trees between Spaces and creates a restricted boundary",
       context do
    space_response =
      context.conn
      |> post(~p"/api/permissions/#{context.workspace.id}/spaces", %{name: "Product"})
      |> json_response(201)

    space_id = space_response["space"]["id"]

    resource =
      context.conn
      |> recycle()
      |> patch(~p"/api/permissions/#{context.workspace.id}/resources/#{context.root.id}", %{
        spaceId: space_id,
        permissionMode: "restricted"
      })
      |> json_response(201)

    assert resource["resource"]["spaceId"] == space_id
    assert resource["resource"]["permissionMode"] == "restricted"
  end

  test "resource administration can move a shared tree into the actor's personal Space",
       context do
    page = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Move me"})
    personal_space = Permissions.ensure_personal_space!(context.workspace, context.owner.id)

    response =
      context.conn
      |> patch(~p"/api/permissions/#{context.workspace.id}/resources/#{page.id}", %{
        spaceId: personal_space.id
      })
      |> json_response(201)

    assert response["resource"]["spaceId"] == personal_space.id
  end

  test "the final workspace owner cannot be demoted or removed", context do
    membership = context.owner

    demotion =
      context.conn
      |> patch(~p"/api/permissions/#{context.workspace.id}/members/#{membership.id}", %{
        accountType: "member"
      })
      |> json_response(422)

    assert demotion["error"] == "last_workspace_owner"

    removal =
      context.conn
      |> recycle()
      |> delete(~p"/api/permissions/#{context.workspace.id}/members/#{membership.id}")
      |> json_response(422)

    assert removal["error"] == "last_workspace_owner"
  end

  test "membership lifecycle preserves private content and only removal clears assignments",
       context do
    %{user: member, token: member_token} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        email: "lifecycle-member@example.local",
        role: "member"
      })

    personal_space = Permissions.ensure_personal_space!(context.workspace, member.id)

    page =
      Blocks.create_root_page_in_space!(
        context.workspace,
        member,
        personal_space,
        "Private project"
      )

    Sidebar.add_page_to_private!(context.workspace, member, page.id)
    membership = member

    {:ok, group} =
      Permissions.create_group(context.owner, context.workspace, %{
        name: "Lifecycle group",
        description: ""
      })

    {:ok, _group_membership} = Permissions.add_group_member(context.owner, group, member.id)
    viewer = Permissions.list_roles(context.workspace.id) |> Enum.find(&(&1.seed_key == "viewer"))

    {:ok, binding} =
      Permissions.create_binding(context.owner, context.workspace, %{
        principal_type: "user",
        principal_id: member.id,
        role_id: viewer.id,
        scope_type: "resource",
        scope_id: context.root.id
      })

    suspended =
      context.conn
      |> patch(~p"/api/permissions/#{context.workspace.id}/members/#{membership.id}", %{
        status: "suspended"
      })
      |> json_response(201)

    assert suspended["membership"]["status"] == "suspended"
    assert Repo.reload!(member).status == "suspended"
    assert Accounts.get_workspace_user_by_session_token(member_token) == nil
    assert Repo.get!(Block, page.id).space_id == personal_space.id

    assert Repo.get_by!(Backend.Permissions.GroupMembership,
             group_id: group.id,
             user_id: member.id
           )

    assert Repo.get!(Backend.Permissions.RoleBinding, binding.id)

    reactivated =
      context.conn
      |> recycle()
      |> patch(~p"/api/permissions/#{context.workspace.id}/members/#{membership.id}", %{
        status: "active"
      })
      |> json_response(201)

    assert reactivated["membership"]["status"] == "active"
    assert Repo.reload!(member).status == "active"

    context.conn
    |> recycle()
    |> delete(~p"/api/permissions/#{context.workspace.id}/members/#{membership.id}")
    |> response(204)

    assert Repo.get!(WorkspaceUser, membership.id).status == "removed"
    assert Repo.get!(Block, page.id).space_id == personal_space.id
    assert Repo.get!(Block, page.id).alive

    refute Repo.get_by(Backend.Permissions.GroupMembership,
             group_id: group.id,
             user_id: member.id
           )

    refute Repo.get(Backend.Permissions.RoleBinding, binding.id)
  end

  test "invited membership has no access until it is activated", context do
    response =
      context.conn
      |> post(~p"/api/permissions/#{context.workspace.id}/members", %{
        email: "pending-invite@example.local",
        name: "Pending Invite",
        accountType: "member",
        status: "invited"
      })
      |> json_response(201)

    assert response["membership"]["status"] == "invited"
    membership = Repo.get!(WorkspaceUser, response["membership"]["id"])
    assert is_nil(membership.joined_at)
    assert membership.workspace_id == context.workspace.id

    activated =
      context.conn
      |> recycle()
      |> patch(~p"/api/permissions/#{context.workspace.id}/members/#{membership.id}", %{
        status: "active"
      })
      |> json_response(201)

    assert activated["membership"]["status"] == "active"
    assert Repo.get!(WorkspaceUser, membership.id).joined_at
  end

  test "resource access endpoint exposes assignable principals and explicit grants", context do
    %{user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        email: "share-target@example.local",
        role: "member"
      })

    permissions =
      context.conn
      |> get(~p"/api/permissions/#{context.workspace.id}")
      |> json_response(200)

    viewer = Enum.find(permissions["roles"], &(&1["seedKey"] == "viewer"))

    context.conn
    |> recycle()
    |> post(~p"/api/permissions/#{context.workspace.id}/bindings", %{
      principalType: "user",
      principalId: member.id,
      roleId: viewer["id"],
      scopeType: "resource",
      scopeId: context.root.id,
      appliesToChildren: true
    })
    |> json_response(201)

    access =
      context.conn
      |> recycle()
      |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{context.root.id}/access")
      |> json_response(200)

    assert Enum.any?(access["members"], &(&1["userId"] == member.id))
    assert [%{"principalId" => principal_id, "roleName" => "Viewer"}] = access["bindings"]
    assert principal_id == member.id

    binding = hd(access["bindings"])
    editor = Enum.find(permissions["roles"], &(&1["seedKey"] == "editor"))

    updated =
      context.conn
      |> recycle()
      |> patch(~p"/api/permissions/#{context.workspace.id}/bindings/#{binding["id"]}", %{
        roleId: editor["id"],
        appliesToChildren: false
      })
      |> json_response(201)

    assert updated["binding"]["roleName"] == "Editor"
    refute updated["binding"]["appliesToChildren"]
  end

  test "sharing is available without permission-policy administration", context do
    %{conn: member_conn, user: member} =
      register_and_log_in_user(build_conn(), %{
        workspace: context.workspace,
        email: "resource-sharer@example.local",
        role: "member"
      })

    editor = Permissions.list_roles(context.workspace.id) |> Enum.find(&(&1.seed_key == "editor"))

    {:ok, _binding} =
      Permissions.create_binding(context.owner, context.workspace, %{
        principalType: "user",
        principalId: member.id,
        roleId: editor.id,
        scopeType: "resource",
        scopeId: context.root.id,
        appliesToChildren: true
      })

    actions =
      member_conn
      |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{context.root.id}/actions")
      |> json_response(200)

    assert actions == %{"canShare" => true, "canManagePermissions" => false}

    share =
      member_conn
      |> recycle()
      |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{context.root.id}/share")
      |> json_response(200)

    assert Enum.any?(share["roles"], &(&1["seedKey"] == "viewer"))
    refute Enum.any?(share["roles"], &(&1["seedKey"] == "space_admin"))
    assert Enum.any?(share["members"], &(&1["id"] == member.id))
    refute Enum.any?(share["members"], &Map.has_key?(&1, "email"))
    assert [%{"canRemove" => false, "id" => owner_binding_id}] = share["bindings"]

    viewer = Enum.find(share["roles"], &(&1["seedKey"] == "viewer"))

    created =
      member_conn
      |> recycle()
      |> post(~p"/api/permissions/#{context.workspace.id}/bindings", %{
        principalType: "user",
        principalId: member.id,
        roleId: viewer["id"],
        scopeType: "resource",
        scopeId: context.root.id,
        appliesToChildren: false
      })
      |> json_response(201)

    assert created["binding"]["roleName"] == "Viewer"

    refused =
      member_conn
      |> recycle()
      |> delete(~p"/api/permissions/#{context.workspace.id}/bindings/#{owner_binding_id}")
      |> json_response(403)

    assert refused["error"] == "forbidden"

    member_conn
    |> recycle()
    |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{context.root.id}/access")
    |> json_response(403)
  end

  describe "member passwords" do
    test "an administrator creates a member who can sign in with the given password", context do
      response =
        context.conn
        |> post(~p"/api/permissions/#{context.workspace.id}/members", %{
          name: "Grace",
          email: "grace@example.local",
          password: "grace-first-password",
          accountType: "member",
          status: "active"
        })
        |> json_response(201)

      assert response["membership"]["name"] == "Grace"

      assert {:ok, _session} =
               sign_in(context.workspace, "grace@example.local", "grace-first-password")
    end

    test "passwords below the minimum length create no member", context do
      response =
        context.conn
        |> post(~p"/api/permissions/#{context.workspace.id}/members", %{
          name: "Short",
          email: "short@example.local",
          password: "short",
          status: "active"
        })
        |> json_response(422)

      assert response["errors"]["password"]
      refute Accounts.get_workspace_user_by_email(context.workspace.id, "short@example.local")
    end

    test "an administrator overrides a member's password and ends their sessions", context do
      %{user: member, token: member_token} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "override@example.local",
          role: "member"
        })

      context.conn
      |> post(~p"/api/permissions/#{context.workspace.id}/members/#{member.id}/password", %{
        password: "brand-new-password"
      })
      |> json_response(201)

      assert {:error, :invalid_credentials} =
               sign_in(context.workspace, "override@example.local", "very-secure-password")

      assert {:ok, _session} =
               sign_in(context.workspace, "override@example.local", "brand-new-password")

      refute Accounts.get_workspace_user_and_session_token_hash(member_token)
    end

    test "ordinary members can't set passwords", context do
      %{conn: member_conn} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "no-password-rights@example.local",
          role: "member"
        })

      member_conn
      |> post(
        ~p"/api/permissions/#{context.workspace.id}/members/#{context.owner.id}/password",
        %{
          password: "taken-over-password"
        }
      )
      |> json_response(403)
    end

    test "only owners set an owner's password", context do
      %{conn: admin_conn, user: admin} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "workspace-admin@example.local",
          role: "member"
        })

      {:ok, role} =
        Permissions.create_role(context.owner, context.workspace, %{
          "name" => "Workspace admin",
          "capabilities" => ["view", "manage_workspace"]
        })

      {:ok, _binding} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => admin.id,
          "roleId" => role.id,
          "scopeType" => "workspace",
          "scopeId" => context.workspace.id
        })

      admin_conn
      |> post(
        ~p"/api/permissions/#{context.workspace.id}/members/#{context.owner.id}/password",
        %{
          password: "taken-over-password"
        }
      )
      |> json_response(403)

      %{user: member} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "admin-target@example.local",
          role: "member"
        })

      admin_conn
      |> recycle()
      |> post(~p"/api/permissions/#{context.workspace.id}/members/#{member.id}/password", %{
        password: "set-by-an-admin"
      })
      |> json_response(201)
    end

    test "non-owner with manage_workspace cannot promote to owner or modify/remove owners",
         context do
      %{conn: admin_conn, user: admin} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "delegated-ws-admin@example.local",
          role: "member"
        })

      {:ok, role} =
        Permissions.create_role(context.owner, context.workspace, %{
          "name" => "Workspace Admin",
          "capabilities" => ["view", "manage_workspace"]
        })

      {:ok, _binding} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => admin.id,
          "roleId" => role.id,
          "scopeType" => "workspace",
          "scopeId" => context.workspace.id
        })

      # Cannot promote self to owner
      admin_conn
      |> patch(~p"/api/permissions/#{context.workspace.id}/members/#{admin.id}", %{
        accountType: "owner"
      })
      |> json_response(403)

      # Cannot demote or suspend an existing owner
      admin_conn
      |> recycle()
      |> patch(~p"/api/permissions/#{context.workspace.id}/members/#{context.owner.id}", %{
        status: "suspended"
      })
      |> json_response(403)

      # Cannot remove an existing owner
      admin_conn
      |> recycle()
      |> delete(~p"/api/permissions/#{context.workspace.id}/members/#{context.owner.id}")
      |> json_response(403)
    end

    test "update_binding enforces delegation on the existing role as well as the new role",
         context do
      %{conn: manager_conn, user: manager} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "perm-only-manager@example.local",
          role: "member"
        })

      %{user: target} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "editor-target@example.local",
          role: "member"
        })

      {:ok, perm_only_role} =
        Permissions.create_role(context.owner, context.workspace, %{
          "name" => "Permission Manager Only",
          "capabilities" => ["view", "manage_resource_permissions"]
        })

      roles = Permissions.list_roles(context.workspace.id)
      viewer = Enum.find(roles, &(&1.seed_key == "viewer"))
      editor = Enum.find(roles, &(&1.seed_key == "editor"))

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => manager.id,
          "roleId" => perm_only_role.id,
          "scopeType" => "resource",
          "scopeId" => context.root.id
        })

      {:ok, editor_binding} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => target.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => context.root.id
        })

      # Manager lacks edit_content, so they cannot downgrade target's Editor binding to Viewer
      res =
        manager_conn
        |> patch(~p"/api/permissions/#{context.workspace.id}/bindings/#{editor_binding.id}", %{
          roleId: viewer.id
        })
        |> json_response(422)

      assert res["error"] == "delegation_denied"
    end

    test "resource_access scopes directory data, hides emails/private agents, and exposes inheritedAccess",
         context do
      %{conn: member_conn, user: member} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "personal-access-member@example.local",
          role: "member"
        })

      {:ok, owner_private_agent} =
        Backend.Agents.create_agent(context.owner, "Owner Secret Bot", access_mode: "owner_read")

      {:ok, group} =
        Permissions.create_group(context.owner, context.workspace, %{name: "Leadership"})

      {:ok, _} = Permissions.add_group_member(context.owner, group, context.owner.id)

      personal_space = Permissions.ensure_personal_space!(context.workspace, member.id)

      personal_page =
        Blocks.create_root_page_in_space!(
          context.workspace,
          member,
          personal_space,
          "My Private Doc"
        )

      access =
        member_conn
        |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{personal_page.id}/access")
        |> json_response(200)

      # Must not leak emails, private agents, or group memberIds
      refute Enum.any?(access["members"], &Map.has_key?(&1, "email"))
      refute Enum.any?(access["members"], &(&1["userId"] == owner_private_agent.id))
      refute Enum.any?(access["groups"], &Map.has_key?(&1, "memberIds"))
      assert access["inheritedAccess"]["space"]["kind"] == "personal"
      assert access["inheritedAccess"]["personalOwner"]["id"] == member.id

      # Shared page exposes inherited Space bindings
      shared_access =
        context.conn
        |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{context.root.id}/access")
        |> json_response(200)

      assert shared_access["inheritedAccess"]["space"]["name"] == "General"

      assert Enum.any?(
               shared_access["inheritedAccess"]["bindings"],
               &(&1["principalType"] == "workspace_members" and &1["sourceType"] == "space")
             )
    end

    test "space admin can open Space settings and delegate Viewer/Editor roles on pages",
         context do
      %{conn: space_admin_conn, user: space_admin} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "space-admin-user@example.local",
          role: "member"
        })

      {:ok, eng} = Permissions.create_space(context.owner, context.workspace, %{name: "Eng"})
      eng_page = Blocks.create_root_page_in_space!(context.workspace, context.owner, eng, "Docs")

      space_admin_role =
        Permissions.list_roles(context.workspace.id) |> Enum.find(&(&1.seed_key == "space_admin"))

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          principalType: "user",
          principalId: space_admin.id,
          roleId: space_admin_role.id,
          scopeType: "space",
          scopeId: eng.id
        })

      # Space admin can load settings scoped to their manageable space
      settings =
        space_admin_conn
        |> get(~p"/api/permissions/#{context.workspace.id}/settings")
        |> json_response(200)

      assert settings["canManageSpaces"] == true
      assert settings["canCreateSpaces"] == false
      assert Enum.map(settings["spaces"], & &1["id"]) == [eng.id]

      # Space admin sees Viewer and Editor in resource_share (workspace caps stripped)
      share =
        space_admin_conn
        |> recycle()
        |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{eng_page.id}/share")
        |> json_response(200)

      role_keys = Enum.map(share["roles"], & &1["seedKey"])
      assert "viewer" in role_keys
      assert "editor" in role_keys
    end

    test "non-owner with invite_members or manage_workspace cannot create an owner via add_member",
         context do
      %{conn: inviter_conn, user: inviter} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "inviter-only@example.local",
          role: "member"
        })

      {:ok, invite_role} =
        Permissions.create_role(context.owner, context.workspace, %{
          "name" => "Inviter + Admin",
          "capabilities" => ["view", "invite_members", "manage_workspace"]
        })

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => inviter.id,
          "roleId" => invite_role.id,
          "scopeType" => "workspace",
          "scopeId" => context.workspace.id
        })

      inviter_conn
      |> post(~p"/api/permissions/#{context.workspace.id}/members", %{
        email: "rogue-owner@example.local",
        name: "Rogue Owner",
        accountType: "owner",
        status: "active",
        password: "super-secret-password"
      })
      |> json_response(403)

      refute Accounts.get_workspace_user_by_email(
               context.workspace.id,
               "rogue-owner@example.local"
             )
    end

    test "update_role rejects modifying a role whose existing capabilities exceed actor's",
         context do
      %{conn: role_mgr_conn, user: role_mgr} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "weak-role-manager@example.local",
          role: "member"
        })

      {:ok, weak_role_mgr} =
        Permissions.create_role(context.owner, context.workspace, %{
          "name" => "Role Manager Only",
          "capabilities" => ["view", "manage_roles"]
        })

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => role_mgr.id,
          "roleId" => weak_role_mgr.id,
          "scopeType" => "workspace",
          "scopeId" => context.workspace.id
        })

      space_admin =
        Permissions.list_roles(context.workspace.id) |> Enum.find(&(&1.seed_key == "space_admin"))

      res =
        role_mgr_conn
        |> patch(~p"/api/permissions/#{context.workspace.id}/roles/#{space_admin.id}", %{
          name: space_admin.name,
          capabilities: ["view"]
        })
        |> json_response(422)

      assert res["error"] == "delegation_denied"
    end

    test "inheritedAccess redacts hidden ancestor titles and directory-hidden member names for guests",
         context do
      %{user: hidden_member} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "hidden-exec@example.local",
          name: "Secret Executive",
          role: "member"
        })

      %{conn: guest_conn, user: guest} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "guest-sharer@example.local",
          role: "guest"
        })

      secret_parent =
        Blocks.create_child!(context.root, context.owner, %{
          type: :page,
          text: "Secret Acquisition Plan"
        })

      {:ok, secret_parent} =
        Permissions.update_resource(context.owner, secret_parent, %{permissionMode: "restricted"})

      child =
        Blocks.create_child!(secret_parent, context.owner, %{
          type: :page,
          text: "Public Press Release"
        })

      roles = Permissions.list_roles(context.workspace.id)
      editor = Enum.find(roles, &(&1.seed_key == "editor"))
      viewer = Enum.find(roles, &(&1.seed_key == "viewer"))

      # Secret Executive has access via the restricted parent
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => hidden_member.id,
          "roleId" => viewer.id,
          "scopeType" => "resource",
          "scopeId" => secret_parent.id,
          "appliesToChildren" => true
        })

      # Guest only has Editor on the child page (cannot view secret_parent, lacks browse_member_directory)
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => guest.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => child.id
        })

      share =
        guest_conn
        |> get(~p"/api/permissions/#{context.workspace.id}/resources/#{child.id}/share")
        |> json_response(200)

      inherited = share["inheritedAccess"]
      refute inherited["restrictedBy"]["title"] == "Secret Acquisition Plan"
      assert inherited["restrictedBy"]["title"] == "Restricted parent page"

      for binding <- inherited["bindings"] do
        refute binding["sourceName"] == "Secret Acquisition Plan"
        refute binding["principalName"] == "Secret Executive"
      end

      # Guest with only a page share in a Space they can't view must not see the Space name
      {:ok, secret_space} =
        Permissions.create_space(context.owner, context.workspace, %{name: "Layoffs 2027"})

      secret_space_page =
        Blocks.create_root_page_in_space!(
          context.workspace,
          context.owner,
          secret_space,
          "Shared Memo"
        )

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "workspace_members",
          "principalId" => context.workspace.id,
          "roleId" => viewer.id,
          "scopeType" => "space",
          "scopeId" => secret_space.id
        })

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => guest.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => secret_space_page.id
        })

      guest_share =
        guest_conn
        |> recycle()
        |> get(
          ~p"/api/permissions/#{context.workspace.id}/resources/#{secret_space_page.id}/share"
        )
        |> json_response(200)

      refute guest_share["inheritedAccess"]["space"]["name"] == "Layoffs 2027"
      assert guest_share["inheritedAccess"]["space"]["name"] == "Workspace space"

      for b <- guest_share["inheritedAccess"]["bindings"] do
        refute b["sourceName"] == "Layoffs 2027"
      end

      # Also check /access when the guest has manage_resource_permissions on the page:
      # neither inheritedAccess nor the top-level spaces list may leak the unviewable Space name.
      {:ok, page_mgr_role} =
        Permissions.create_role(context.owner, context.workspace, %{
          "name" => "Page Perm Mgr",
          "capabilities" => ["view", "manage_resource_permissions"]
        })

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => guest.id,
          "roleId" => page_mgr_role.id,
          "scopeType" => "resource",
          "scopeId" => secret_space_page.id
        })

      guest_access =
        guest_conn
        |> recycle()
        |> get(
          ~p"/api/permissions/#{context.workspace.id}/resources/#{secret_space_page.id}/access"
        )
        |> json_response(200)

      refute guest_access["inheritedAccess"]["space"]["name"] == "Layoffs 2027"

      for sp <- guest_access["spaces"] do
        refute sp["name"] == "Layoffs 2027"
      end
    end

    test "people endpoint with mode=share searches share targets server-side", context do
      %{user: target} =
        register_and_log_in_user(build_conn(), %{
          workspace: context.workspace,
          email: "searchable-zara@example.local",
          name: "Zara Quant",
          role: "member"
        })

      res =
        context.conn
        |> get(
          ~p"/api/workspaces/#{context.workspace.id}/people?resourceId=#{context.root.id}&mode=share&query=Zara"
        )
        |> json_response(200)

      assert Enum.any?(res["people"], &(&1["id"] == target.id and &1["name"] == "Zara Quant"))
    end
  end

  defp sign_in(workspace, email, password) do
    Accounts.authenticate_session(workspace.id, email, password)
  end
end
