defmodule Backend.AuthzTest do
  use Backend.DataCase

  alias Backend.{Accounts, Authz, Blocks, Permissions, Repo}
  alias Backend.Authz.Classes
  alias Backend.Permissions.Role

  import Ecto.Query

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Permission Owner",
        email: "permission-owner@example.local",
        password: "very-secure-password",
        workspace_name: "Permission Workspace"
      })

    %{owner: owner, workspace: workspace, root: root}
  end

  test "many users answered at once get what each gets checked alone", context do
    %{owner: owner, workspace: workspace, root: root} = context
    [member, other] = for n <- 1..2, do: user!(workspace, "classes-#{n}@example.local", "member")

    [guest, outsider] =
      for n <- 1..2, do: user!(workspace, "classes-g#{n}@example.local", "guest")

    role = fn key -> Repo.get_by!(Role, workspace_id: workspace.id, seed_key: key) end
    {:ok, group} = Permissions.create_group(owner, workspace, %{name: "Classes"})

    for user <- [member, guest],
        do: {:ok, _} = Permissions.add_group_member(owner, group, user.id)

    share = fn type, id, role_key, block, actor ->
      {:ok, _} =
        Permissions.create_binding(actor, workspace, %{
          principalType: type,
          principalId: id,
          roleId: role.(role_key).id,
          scopeType: "resource",
          scopeId: block.id
        })
    end

    open = Blocks.create_child!(root, owner, %{type: :page, text: "Open"})
    restricted = Blocks.create_child!(root, owner, %{type: :page, text: "Restricted"})
    {:ok, _} = Permissions.update_resource(owner, restricted, %{permissionMode: "restricted"})
    below = Blocks.create_child!(restricted, owner, %{type: :page, text: "Below"})
    personal_space = Permissions.ensure_personal_space!(workspace, member.id)
    personal = Blocks.create_root_page_in_space!(workspace, member, personal_space, "Mine")
    shared_personal = Blocks.create_child!(personal, member, %{type: :page, text: "Shared"})

    share.("user", guest.id, "viewer", open, owner)
    share.("user", other.id, "viewer", restricted, owner)
    share.("user", other.id, "editor", below, owner)
    share.("group", group.id, "editor", below, owner)
    share.("workspace_members", workspace.id, "editor", open, owner)
    share.("user", other.id, "viewer", shared_personal, member)

    users = [owner, member, other, guest, outsider]
    blocks = [root, open, restricted, below, personal, shared_personal]
    blocks = Repo.all(from b in Backend.Blocks.Block, where: b.id in ^Enum.map(blocks, & &1.id))
    resources = Authz.block_resources(blocks)
    index = Authz.binding_index(workspace.id)
    context = Classes.context(Authz.user_principals(Enum.map(users, & &1.id), workspace.id))
    described = Enum.map(blocks, &Classes.describe(&1, resources, index))
    answers = Classes.evaluate(described, context, resources)

    for user <- users, block <- blocks do
      alone = Authz.with_fresh_cache(fn -> Authz.effective_capability_mask(user, block) end)

      assert Classes.mask(answers[block.id], user.account_type, user.id) == alone,
             "#{user.account_type} #{user.id} on #{block.text}"
    end

    # The answers are the users' account types', and only some users' own.
    assert map_size(answers[below.id].own) < length(users)

    # Conversations: a page's chat, channels of their own (open, restricted and shared, in a
    # personal Space), a thread, and a deleted page's chat.
    page_chat = Backend.Messages.create_channel_for_block!(restricted, owner.id)
    deleted = Blocks.create_child!(root, owner, %{type: :page, text: "Deleted"})
    deleted_chat = Backend.Messages.create_channel_for_block!(deleted, owner.id)
    deleted |> Ecto.Changeset.change(alive: false) |> Repo.update!()
    {:ok, open_channel} = Backend.Messages.create_channel(owner, workspace.id)
    {:ok, closed_channel} = Backend.Messages.create_channel(owner, workspace.id)

    closed_channel =
      closed_channel |> Ecto.Changeset.change(permission_mode: "restricted") |> Repo.update!()

    {:ok, personal_channel} =
      Backend.Messages.create_channel(member, workspace.id, %{space_id: personal_space.id})

    share.("user", other.id, "viewer", closed_channel, owner)
    share.("group", group.id, "editor", closed_channel, owner)
    share.("user", guest.id, "viewer", personal_channel, member)
    {:ok, message} = Backend.Messages.create_message(owner, closed_channel.id, %{body: "On"})
    {:ok, thread} = Backend.Messages.create_thread(owner, message.id)

    index = Authz.binding_index(workspace.id)

    for conversation <- [
          page_chat,
          deleted_chat,
          open_channel,
          closed_channel,
          personal_channel,
          thread
        ] do
      {conversation, resources} = Authz.conversation_resources(conversation.id)

      answers =
        case Classes.describe(conversation, resources, index) do
          nil -> nil
          described -> Classes.evaluate([described], context, resources)[described.block.id]
        end

      for user <- users do
        alone =
          Authz.with_fresh_cache(fn -> Authz.can_conversation?(user, :view, conversation) end)

        together =
          answers != nil and
            Backend.Permissions.Capabilities.includes?(
              Classes.mask(answers, user.account_type, user.id),
              :view
            )

        assert together == alone, "#{user.account_type} #{user.id} on #{conversation.id}"
      end
    end
  end

  test "ordinary members receive the editable default viewer role", context do
    member = user!(context.workspace, "permission-member@example.local", "member")

    assert Authz.can?(member, :view, context.root)
    refute Authz.can?(member, :edit_content, context.root)

    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    assert {:ok, _} =
             Permissions.update_role(context.owner, viewer, %{capabilities: ["view", "comment"]})

    assert Authz.can?(member, :comment, context.root)
  end

  test "personal spaces isolate their owner's content from shared Space grants", context do
    member = user!(context.workspace, "personal-member@example.local", "member")
    personal_space = Permissions.ensure_personal_space!(context.workspace, context.owner.id)

    personal =
      Blocks.create_root_page_in_space!(
        context.workspace,
        context.owner,
        personal_space,
        "Private"
      )

    assert personal.space_id == personal_space.id
    assert personal_space.kind == "personal"
    assert personal_space.owner_user_id == context.owner.id
    assert Authz.can?(context.owner, :manage_resource_permissions, personal)
    refute Authz.can?(member, :view, personal)
  end

  test "workspace owners see a member's personal Space only where it's shared with them",
       context do
    member = user!(context.workspace, "personal-of-member@example.local", "member")
    personal_space = Permissions.ensure_personal_space!(context.workspace, member.id)

    personal =
      Blocks.create_root_page_in_space!(context.workspace, member, personal_space, "Mine")

    shared = Blocks.create_child!(personal, member, %{type: :page, text: "Shared"})

    refute Authz.can?(context.owner, :view, personal)
    refute Authz.can?(context.owner, :view, shared)
    refute Authz.can?(context.owner, :manage_space_members, personal_space)
    assert Authz.can?(member, :view, personal)

    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    assert {:ok, _} =
             Permissions.create_binding(member, context.workspace, %{
               principalType: "user",
               principalId: context.owner.id,
               roleId: viewer.id,
               scopeType: "resource",
               scopeId: shared.id,
               appliesToChildren: true
             })

    assert Authz.can?(context.owner, :view, shared)
    refute Authz.can?(context.owner, :view, personal)
    refute Authz.can?(context.owner, :edit_content, shared)

    # Page rights the member doesn't have can't be handed out.
    {:ok, space_admin} =
      Permissions.create_role(context.owner, context.workspace, %{
        name: "Manages spaces",
        capabilities: ["view", "manage_space"]
      })

    assert {:error, :delegation_denied} =
             Permissions.create_binding(member, context.workspace, %{
               principalType: "user",
               principalId: context.owner.id,
               roleId: space_admin.id,
               scopeType: "resource",
               scopeId: shared.id,
               appliesToChildren: true
             })
  end

  test "sharing adds access without moving a page out of its personal Space", context do
    guest = user!(context.workspace, "personal-share@example.local", "guest")
    personal_space = Permissions.ensure_personal_space!(context.workspace, context.owner.id)

    personal =
      Blocks.create_root_page_in_space!(
        context.workspace,
        context.owner,
        personal_space,
        "Shared private page"
      )

    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    assert {:ok, _} =
             Permissions.create_binding(context.owner, context.workspace, %{
               principalType: "user",
               principalId: guest.id,
               roleId: viewer.id,
               scopeType: "resource",
               scopeId: personal.id,
               appliesToChildren: true
             })

    assert Authz.can?(guest, :view, personal)
    assert Repo.reload!(personal).space_id == personal_space.id
  end

  test "ordinary members may create roots in their personal Space but not in a read-only shared Space",
       context do
    member = user!(context.workspace, "personal-create@example.local", "member")
    personal_space = Permissions.ensure_personal_space!(context.workspace, member.id)
    personal_id = Ecto.UUID.generate()

    assert :ok =
             Authz.authorize_transactions(
               member,
               context.workspace,
               set_payload(personal_id, personal_space.id)
             )

    shared_space = Permissions.first_shared_space!(context.workspace.id)

    assert {:error,
            {:forbidden,
             %{
               capability: "create_resource",
               scopeType: "space",
               scopeId: shared_space_id
             }}} =
             Authz.authorize_transactions(
               member,
               context.workspace,
               set_payload(Ecto.UUID.generate(), shared_space.id)
             )

    assert shared_space_id == shared_space.id
  end

  test "guests only see resources explicitly shared with them", context do
    guest = user!(context.workspace, "permission-guest@example.local", "guest")
    child = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Shared"})
    refute Authz.can?(guest, :view, context.root)
    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    assert {:ok, _} =
             Permissions.create_binding(context.owner, context.workspace, %{
               principalType: "user",
               principalId: guest.id,
               roleId: viewer.id,
               scopeType: "resource",
               scopeId: child.id,
               appliesToChildren: true
             })

    assert Authz.can?(guest, :view, child)
    refute Authz.can?(guest, :view, context.root)
  end

  test "restricted descendants stop Space inheritance while workspace owners retain recovery",
       context do
    member = user!(context.workspace, "restricted-member@example.local", "member")
    child = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Restricted"})
    text = Blocks.create_child!(child, context.owner, %{type: :text, text: "Secret"})
    assert Authz.can?(member, :view, child)

    assert {:ok, restricted} =
             Permissions.update_resource(context.owner, child, %{permissionMode: "restricted"})

    refute Authz.can?(member, :view, restricted)
    refute Authz.can?(member, :view, text)
    assert Authz.can?(context.owner, :view, restricted)
    assert Authz.can?(context.owner, :manage_resource_permissions, restricted)
  end

  test "group roles compose and inherit through resource children", context do
    member = user!(context.workspace, "group-member@example.local", "guest")
    child = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Group page"})
    text = Blocks.create_child!(child, context.owner, %{type: :text, text: "Group text"})
    {:ok, group} = Permissions.create_group(context.owner, context.workspace, %{name: "Design"})
    {:ok, _} = Permissions.add_group_member(context.owner, group, member.id)
    editor = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "editor")

    assert {:ok, _} =
             Permissions.create_binding(context.owner, context.workspace, %{
               principalType: "group",
               principalId: group.id,
               roleId: editor.id,
               scopeType: "resource",
               scopeId: child.id,
               appliesToChildren: true
             })

    assert Authz.can?(member, :edit_content, child)
    assert Authz.can?(member, :edit_content, text)
  end

  test "Space roles apply to all trees in that Space and resources can move between Spaces",
       context do
    member = user!(context.workspace, "space-member@example.local", "guest")

    {:ok, product} =
      Permissions.create_space(context.owner, context.workspace, %{name: "Product"})

    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    assert {:ok, _} =
             Permissions.create_binding(context.owner, context.workspace, %{
               principalType: "user",
               principalId: member.id,
               roleId: viewer.id,
               scopeType: "space",
               scopeId: product.id,
               appliesToChildren: true
             })

    assert {:ok, moved} =
             Permissions.update_resource(context.owner, context.root, %{spaceId: product.id})

    assert moved.space_id == product.id
    assert Authz.can?(member, :view, moved)
  end

  test "set operation rejects mismatched pointer.id / args.id and self-parent or cyclic new parents",
       context do
    member = user!(context.workspace, "set-bypass-member@example.local", "member")
    guest = user!(context.workspace, "set-bypass-guest@example.local", "guest")
    personal_space = Permissions.ensure_personal_space!(context.workspace, member.id)
    shared_space = Permissions.first_shared_space!(context.workspace.id)

    personal_page =
      Blocks.create_root_page_in_space!(context.workspace, member, personal_space, "Personal")

    # 1. Mismatched pointer.id (editable personal page) vs args.id (new page in read-only shared space)
    mismatched_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => personal_page.id},
              "args" => %{
                "id" => Ecto.UUID.generate(),
                "type" => "page",
                "space_id" => shared_space.id
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "edit_content"}}} =
             Authz.authorize_transactions(member, context.workspace, mismatched_payload)

    # 2. Self-parenting bypass attempt by zero-permission guest
    self_id = Ecto.UUID.generate()

    self_parent_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => self_id},
              "args" => %{
                "id" => self_id,
                "type" => "page",
                "parent_id" => self_id,
                "space_id" => shared_space.id
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(guest, context.workspace, self_parent_payload)

    # 3. Two-node cyclic parent bypass attempt by zero-permission guest
    id_a = Ecto.UUID.generate()
    id_b = Ecto.UUID.generate()

    cycle_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => id_a},
              "args" => %{
                "id" => id_a,
                "type" => "page",
                "parent_id" => id_b,
                "space_id" => shared_space.id
              }
            },
            %{
              "command" => "set",
              "pointer" => %{"id" => id_b},
              "args" => %{
                "id" => id_b,
                "type" => "page",
                "parent_id" => id_a,
                "space_id" => shared_space.id
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(guest, context.workspace, cycle_payload)

    # 4. Mixed-case UUID self-parent bypass attempt by zero-permission guest
    lower_id = Ecto.UUID.generate()
    upper_id = String.upcase(lower_id)

    mixed_case_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => lower_id},
              "args" => %{
                "id" => lower_id,
                "type" => "page",
                "parent_id" => upper_id,
                "space_id" => shared_space.id
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(guest, context.workspace, mixed_case_payload)

    # 5. Nonexistent parent_id fails closed
    nonexistent_parent_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => Ecto.UUID.generate()},
              "args" => %{
                "id" => Ecto.UUID.generate(),
                "type" => "page",
                "parent_id" => Ecto.UUID.generate(),
                "space_id" => shared_space.id
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, _}} =
             Authz.authorize_transactions(guest, context.workspace, nonexistent_parent_payload)

    orphan_id = Ecto.UUID.generate()

    nonexistent_parent_matching_id_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => orphan_id},
              "args" => %{
                "id" => orphan_id,
                "type" => "page",
                "parent_id" => Ecto.UUID.generate(),
                "space_id" => shared_space.id
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(
               guest,
               context.workspace,
               nonexistent_parent_matching_id_payload
             )

    # 6. New parent without a space_id returns forbidden instead of crashing
    root_no_space = Ecto.UUID.generate()
    child_under_no_space = Ecto.UUID.generate()

    no_space_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => child_under_no_space},
              "args" => %{
                "id" => child_under_no_space,
                "type" => "page",
                "parent_id" => root_no_space
              }
            },
            %{
              "command" => "set",
              "pointer" => %{"id" => root_no_space},
              "args" => %{
                "id" => root_no_space,
                "type" => "page"
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_resource", scopeType: "space"}}} =
             Authz.authorize_transactions(guest, context.workspace, no_space_payload)

    # 7. Defense-in-depth in Apply rejects mixed-case self-parent directly
    assert_raise ArgumentError, ~r/cannot be its own parent/, fn ->
      Backend.Operations.Apply.apply!(context.workspace.id, guest.id, %{
        "command" => "set",
        "pointer" => %{"id" => lower_id},
        "args" => %{
          "id" => lower_id,
          "type" => "page",
          "parent_id" => upper_id,
          "space_id" => shared_space.id
        }
      })
    end
  end

  test "SCIM group revocation and large changing_access fall back to page_reset_sequence",
       context do
    member = user!(context.workspace, "scim-reset-member@example.local", "member")
    {:ok, space} = Permissions.create_space(context.owner, context.workspace, %{name: "Eng"})
    page = Blocks.create_root_page_in_space!(context.workspace, context.owner, space, "Secret")
    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    {:ok, group} =
      Backend.Accounts.SCIM.create_group(context.workspace, %{
        "displayName" => "SCIM Eng",
        "members" => [%{"value" => member.id}]
      })

    {:ok, _binding} =
      Permissions.create_binding(context.owner, context.workspace, %{
        principalType: "group",
        principalId: group.id,
        roleId: viewer.id,
        scopeType: "space",
        scopeId: space.id
      })

    {:ok, initial} = Backend.PageSync.catch_up(member, nil)
    assert Enum.any?(initial.pages, &(&1.id == page.id))

    # Removing member via SCIM triggers reset on next catch_up and drops revoked page
    {:ok, _updated_group} =
      Backend.Accounts.SCIM.replace_group(context.workspace, group.id, %{
        "displayName" => "SCIM Eng",
        "members" => []
      })

    {:ok, after_scim} = Backend.PageSync.catch_up(member, initial.cursor)
    assert after_scim.reset == true
    refute Enum.any?(after_scim.pages, &(&1.id == page.id))

    # Threshold fallback in PageSync.changing_access
    prev = Application.get_env(:backend, :page_access_loss_max_pairs)
    Application.put_env(:backend, :page_access_loss_max_pairs, 0)

    try do
      {:ok, direct_binding} =
        Permissions.create_binding(context.owner, context.workspace, %{
          principalType: "user",
          principalId: member.id,
          roleId: viewer.id,
          scopeType: "space",
          scopeId: space.id
        })

      {:ok, before_revoke} = Backend.PageSync.catch_up(member, nil)
      assert Enum.any?(before_revoke.pages, &(&1.id == page.id))

      {:ok, _} = Permissions.delete_binding(context.owner, direct_binding)

      {:ok, after_revoke} = Backend.PageSync.catch_up(member, before_revoke.cursor)
      assert after_revoke.reset == true
      refute Enum.any?(after_revoke.pages, &(&1.id == page.id))
    after
      if is_nil(prev),
        do: Application.delete_env(:backend, :page_access_loss_max_pairs),
        else: Application.put_env(:backend, :page_access_loss_max_pairs, prev)
    end
  end

  test "agent_access with direct space binding does not crash", context do
    {:ok, agent} = Backend.Agents.create_agent(context.owner, "Space Bot")
    space = Permissions.first_shared_space!(context.workspace.id)
    viewer = Repo.get_by!(Role, workspace_id: context.workspace.id, seed_key: "viewer")

    {:ok, _binding} =
      Permissions.create_binding(context.owner, context.workspace, %{
        principalType: "user",
        principalId: agent.id,
        roleId: viewer.id,
        scopeType: "space",
        scopeId: space.id
      })

    assert {:ok, access} = Backend.Agents.agent_access(context.owner, agent.id)
    assert Enum.any?(access.access, &(&1.type == "space" and &1.canRevoke == true))
  end

  test "mixed-case UUIDs in set + update cannot bypass app_embed or app table authorization",
       context do
    member = user!(context.workspace, "embed-case-member@example.local", "member")
    app_mgr = user!(context.workspace, "app-case-mgr@example.local", "member")
    personal_space = Permissions.ensure_personal_space!(context.workspace, member.id)

    personal_page =
      Blocks.create_root_page_in_space!(context.workspace, member, personal_space, "Mine")

    # Restricted app that member cannot view/share
    secret_app =
      Blocks.create_child!(context.root, context.owner, %{type: :app, text: "Secret App"})

    {:ok, secret_app} =
      Permissions.update_resource(context.owner, secret_app, %{permissionMode: "restricted"})

    # 1. Mixed-case set app_embed {} followed by uppercase update {appId: secret_app.id}
    embed_id = Ecto.UUID.generate()

    embed_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => embed_id},
              "args" => %{
                "id" => embed_id,
                "type" => "app_embed",
                "parent_id" => personal_page.id,
                "properties" => %{}
              }
            },
            %{
              "command" => "update",
              "pointer" => %{"id" => String.upcase(embed_id)},
              "args" => %{
                "properties" => %{"appId" => secret_app.id}
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "share_resource"}}} =
             Authz.authorize_transactions(member, context.workspace, embed_payload)

    # 2. Mixed-case set app {} followed by uppercase update binding a restricted table
    {:ok, app_role} =
      Permissions.create_role(context.owner, context.workspace, %{
        "name" => "App Dev",
        "capabilities" => ["view", "manage_apps"]
      })

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => app_mgr.id,
        "roleId" => app_role.id,
        "scopeType" => "workspace",
        "scopeId" => context.workspace.id
      })

    mgr_space = Permissions.ensure_personal_space!(context.workspace, app_mgr.id)

    secret_table =
      Blocks.create_child!(context.root, context.owner, %{type: :table, text: "Secret Table"})

    {:ok, secret_table} =
      Permissions.update_resource(context.owner, secret_table, %{permissionMode: "restricted"})

    new_app_id = Ecto.UUID.generate()

    app_table_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => new_app_id},
              "args" => %{
                "id" => new_app_id,
                "type" => "app",
                "space_id" => mgr_space.id,
                "properties" => %{}
              }
            },
            %{
              "command" => "update",
              "pointer" => %{"id" => String.upcase(new_app_id)},
              "args" => %{
                "properties" => %{
                  "tables" => [%{"alias" => "secret", "tableId" => secret_table.id}]
                }
              }
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "edit_content"}}} =
             Authz.authorize_transactions(app_mgr, context.workspace, app_table_payload)
  end

  test "setParent and listAfter reject self-parenting and descendant cycles cleanly", context do
    parent = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Parent"})
    child = Blocks.create_child!(parent, context.owner, %{type: :page, text: "Child"})

    # setParent: moving parent under its own child
    cycle_set_parent = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "setParent",
              "pointer" => %{"id" => parent.id},
              "args" => %{"parentId" => child.id}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(context.owner, context.workspace, cycle_set_parent)

    # setParent: moving parent under itself
    self_set_parent = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "setParent",
              "pointer" => %{"id" => parent.id},
              "args" => %{"parentId" => parent.id}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(context.owner, context.workspace, self_set_parent)

    # listAfter: moving parent into child's children list
    cycle_list_after = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "listAfter",
              "pointer" => %{"id" => child.id},
              "args" => %{"id" => parent.id}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(context.owner, context.workspace, cycle_list_after)

    # Multi-op cycle in a single transaction is also rejected cleanly
    two_step_cycle = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "setParent",
              "pointer" => %{"id" => child.id},
              "args" => %{"parentId" => context.root.id}
            },
            %{
              "command" => "setParent",
              "pointer" => %{"id" => parent.id},
              "args" => %{"parentId" => child.id}
            },
            %{
              "command" => "listAfter",
              "pointer" => %{"id" => parent.id},
              "args" => %{"id" => child.id}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_child"}}} =
             Authz.authorize_transactions(context.owner, context.workspace, two_step_cycle)

    # Defense-in-depth in Apply also refuses cycles without hanging Postgres
    assert_raise ArgumentError, ~r/descendants/, fn ->
      Backend.Operations.Apply.apply!(context.workspace.id, context.owner.id, %{
        "command" => "setParent",
        "pointer" => %{"table" => "block", "id" => parent.id},
        "args" => %{"parentId" => child.id}
      })
    end
  end

  test "update with parent_id and list move commands enforce parent, cycle, embed, app, and create_child checks",
       context do
    guest = user!(context.workspace, "move-guest@example.local", "guest")
    member = user!(context.workspace, "move-member@example.local", "member")
    roles = Permissions.list_roles(context.workspace.id)
    editor = Enum.find(roles, &(&1.seed_key == "editor"))

    page_a = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Page A"})
    child_of_a = Blocks.create_child!(page_a, context.owner, %{type: :page, text: "Child A"})

    restricted_target =
      Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Restricted"})

    {:ok, restricted_target} =
      Permissions.update_resource(context.owner, restricted_target, %{
        permissionMode: "restricted"
      })

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => editor.id,
        "scopeType" => "resource",
        "scopeId" => page_a.id
      })

    # 1. update with non-nil parent_id is rejected for unviewable target and cycles
    for target_id <- [restricted_target.id, child_of_a.id] do
      payload = %{
        "transactions" => [
          %{
            "operations" => [
              %{
                "command" => "update",
                "pointer" => %{"id" => page_a.id},
                "args" => %{"parent_id" => target_id}
              }
            ]
          }
        ]
      }

      assert {:error, {:forbidden, %{capability: "create_child"}}} =
               Authz.authorize_transactions(guest, context.workspace, payload)
    end

    # Defense-in-depth: Apply rejects non-nil parent_id in update
    assert_raise ArgumentError, ~r/setParent/, fn ->
      Backend.Operations.Apply.apply!(context.workspace.id, context.owner.id, %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => page_a.id},
        "args" => %{"parent_id" => restricted_target.id}
      })
    end

    # 2. update with parent_id: nil requires :create_resource on the space
    detach_payload = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "update",
              "pointer" => %{"id" => page_a.id},
              "args" => %{"parent_id" => nil}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_resource"}}} =
             Authz.authorize_transactions(guest, context.workspace, detach_payload)

    assert :ok = Authz.authorize_transactions(context.owner, context.workspace, detach_payload)

    # 3. listAfter, listBefore, insertChildrenAfter reject moving an app_embed without :share_resource
    secret_app =
      Blocks.create_child!(context.root, context.owner, %{type: :app, text: "Locked App"})

    {:ok, secret_app} =
      Permissions.update_resource(context.owner, secret_app, %{permissionMode: "restricted"})

    host_page = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Host"})
    other_page = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Other"})

    for scope_id <- [host_page.id, other_page.id] do
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => member.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => scope_id
        })
    end

    embed =
      Blocks.create_child!(host_page, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })

    for move_op <- [
          %{
            "command" => "setParent",
            "pointer" => %{"id" => embed.id},
            "args" => %{"parentId" => other_page.id}
          },
          %{
            "command" => "listAfter",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"id" => embed.id}
          },
          %{
            "command" => "listBefore",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"id" => embed.id}
          },
          %{
            "command" => "insertChildrenAfter",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"ids" => [embed.id]}
          },
          %{
            "command" => "update",
            "pointer" => %{"id" => embed.id},
            "args" => %{"parent_id" => nil}
          }
        ] do
      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               Authz.authorize_transactions(member, context.workspace, %{
                 "transactions" => [%{"operations" => [move_op]}]
               })
    end

    # 4. listAfter, listBefore, insertChildrenAfter reject moving an :app without :manage_apps
    open_app =
      Blocks.create_child!(host_page, context.owner, %{type: :app, text: "Open App"})

    for move_op <- [
          %{
            "command" => "setParent",
            "pointer" => %{"id" => open_app.id},
            "args" => %{"parentId" => other_page.id}
          },
          %{
            "command" => "listAfter",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"id" => open_app.id}
          },
          %{
            "command" => "listBefore",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"id" => open_app.id}
          },
          %{
            "command" => "insertChildrenAfter",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"ids" => [open_app.id]}
          }
        ] do
      assert {:error, {:forbidden, %{capability: "manage_apps"}}} =
               Authz.authorize_transactions(member, context.workspace, %{
                 "transactions" => [%{"operations" => [move_op]}]
               })
    end

    # 5. Moving a block into a parent via list commands requires :create_child (reordering does not)
    {:ok, edit_only_role} =
      Permissions.create_role(context.owner, context.workspace, %{
        "name" => "Edit Only",
        "capabilities" => ["view", "edit_content"]
      })

    edit_only_user = user!(context.workspace, "edit-only@example.local", "guest")
    target_parent = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "P"})
    existing_child = Blocks.create_child!(target_parent, context.owner, %{type: :text, text: "T"})
    foreign_child = Blocks.create_child!(host_page, context.owner, %{type: :page, text: "F"})

    for scope_id <- [target_parent.id, foreign_child.id] do
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => edit_only_user.id,
          "roleId" => edit_only_role.id,
          "scopeType" => "resource",
          "scopeId" => scope_id
        })
    end

    # Reordering existing_child within target_parent succeeds with only :edit_content
    assert :ok =
             Authz.authorize_transactions(edit_only_user, context.workspace, %{
               "transactions" => [
                 %{
                   "operations" => [
                     %{
                       "command" => "listAfter",
                       "pointer" => %{"id" => target_parent.id},
                       "args" => %{"id" => existing_child.id}
                     }
                   ]
                 }
               ]
             })

    # Moving foreign_child into target_parent requires :create_child
    for move_op <- [
          %{
            "command" => "listAfter",
            "pointer" => %{"id" => target_parent.id},
            "args" => %{"id" => foreign_child.id}
          },
          %{
            "command" => "listBefore",
            "pointer" => %{"id" => target_parent.id},
            "args" => %{"id" => foreign_child.id}
          },
          %{
            "command" => "insertChildrenAfter",
            "pointer" => %{"id" => target_parent.id},
            "args" => %{"ids" => [foreign_child.id]}
          }
        ] do
      assert {:error, {:forbidden, %{capability: "create_child"}}} =
               Authz.authorize_transactions(edit_only_user, context.workspace, %{
                 "transactions" => [%{"operations" => [move_op]}]
               })
    end
  end

  test "replayed transaction with forged createTableRow cannot bypass authz, while legitimate resends work",
       context do
    guest = user!(context.workspace, "replay-guest@example.local", "guest")
    roles = Permissions.list_roles(context.workspace.id)
    editor = Enum.find(roles, &(&1.seed_key == "editor"))

    guest_table =
      Blocks.create_child!(context.root, context.owner, %{type: :table, text: "Guest Table"})

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => editor.id,
        "scopeType" => "resource",
        "scopeId" => guest_table.id
      })

    victim =
      Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Secret Victim"})

    {:ok, victim} =
      Permissions.update_resource(context.owner, victim, %{permissionMode: "restricted"})

    device_id = "device-replay-test"
    tx1_id = Ecto.UUID.generate()
    real_row_id = Ecto.UUID.generate()

    tx1_payload = %{
      "workspaceId" => context.workspace.id,
      "requestId" => Ecto.UUID.generate(),
      "deviceId" => device_id,
      "transactions" => [
        %{
          "clientTransactionId" => tx1_id,
          "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "operations" => [
            %{
              "command" => "createTableRow",
              "pointer" => %{"table" => "block", "id" => real_row_id},
              "args" => %{"tableId" => guest_table.id}
            }
          ]
        }
      ]
    }

    assert :ok = Authz.authorize_transactions(guest, context.workspace, tx1_payload)
    Backend.Operations.submit!(tx1_payload, guest)

    # Legitimate offline resend of the already-applied createTableRow transaction still passes
    assert :ok = Authz.authorize_transactions(guest, context.workspace, tx1_payload)
    Backend.Operations.submit!(tx1_payload, guest)

    # Replay attack: resend T1 stuffed with forged createTableRow(victim.id) + T2 deleting victim
    attack_payload = %{
      "workspaceId" => context.workspace.id,
      "requestId" => Ecto.UUID.generate(),
      "deviceId" => device_id,
      "transactions" => [
        %{
          "clientTransactionId" => tx1_id,
          "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "operations" => [
            %{
              "command" => "createTableRow",
              "pointer" => %{"table" => "block", "id" => victim.id},
              "args" => %{"tableId" => guest_table.id}
            }
          ]
        },
        %{
          "clientTransactionId" => Ecto.UUID.generate(),
          "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "operations" => [
            %{
              "command" => "update",
              "pointer" => %{"table" => "block", "id" => victim.id},
              "args" => %{"alive" => false}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "delete_content"}}} =
             Authz.authorize_transactions(guest, context.workspace, attack_payload)

    assert Repo.get!(Backend.Blocks.Block, victim.id).alive == true

    # A fresh createTableRow colliding with an existing block ID is also rejected
    collision_payload = %{
      "workspaceId" => context.workspace.id,
      "requestId" => Ecto.UUID.generate(),
      "deviceId" => device_id,
      "transactions" => [
        %{
          "clientTransactionId" => Ecto.UUID.generate(),
          "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "operations" => [
            %{
              "command" => "createTableRow",
              "pointer" => %{"table" => "block", "id" => victim.id},
              "args" => %{"tableId" => guest_table.id}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "edit_content"}}} =
             Authz.authorize_transactions(guest, context.workspace, collision_payload)
  end

  test "listRemove detach, typed update restores, and container moves enforce permissions",
       context do
    guest = user!(context.workspace, "detach-guest@example.local", "guest")
    member = user!(context.workspace, "container-member@example.local", "member")
    app_mgr = user!(context.workspace, "typed-app-mgr@example.local", "member")
    roles = Permissions.list_roles(context.workspace.id)
    editor = Enum.find(roles, &(&1.seed_key == "editor"))

    restricted_parent =
      Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Restricted"})

    {:ok, restricted_parent} =
      Permissions.update_resource(context.owner, restricted_parent, %{
        permissionMode: "restricted"
      })

    child_page =
      Blocks.create_child!(restricted_parent, context.owner, %{type: :page, text: "Child"})

    other_restricted =
      Blocks.create_child!(restricted_parent, context.owner, %{type: :page, text: "Sibling"})

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => editor.id,
        "scopeType" => "resource",
        "scopeId" => restricted_parent.id,
        "appliesToChildren" => true
      })

    # 1. Standalone listRemove detaching an alive child to Space root requires :create_resource
    detach_via_list_remove = %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "listRemove",
              "pointer" => %{"table" => "block", "id" => restricted_parent.id},
              "args" => %{"id" => child_page.id}
            }
          ]
        }
      ]
    }

    assert {:error, {:forbidden, %{capability: "create_resource"}}} =
             Authz.authorize_transactions(guest, context.workspace, detach_via_list_remove)

    # Normal move [listRemove, setParent] within restricted tree still succeeds through submit!
    move_tx = %{
      "workspaceId" => context.workspace.id,
      "requestId" => Ecto.UUID.generate(),
      "deviceId" => "dev-move",
      "transactions" => [
        %{
          "clientTransactionId" => Ecto.UUID.generate(),
          "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "operations" => [
            %{
              "command" => "listRemove",
              "pointer" => %{"table" => "block", "id" => restricted_parent.id},
              "args" => %{"id" => child_page.id}
            },
            %{
              "command" => "setParent",
              "pointer" => %{"table" => "block", "id" => child_page.id},
              "args" => %{"parentId" => other_restricted.id}
            }
          ]
        }
      ]
    }

    assert :ok = Authz.authorize_transactions(guest, context.workspace, move_tx)
    Backend.Operations.submit!(move_tx, guest)
    assert Repo.get!(Backend.Blocks.Block, child_page.id).parent_id == other_restricted.id

    # Normal delete [update(alive: false), listRemove] still succeeds through submit!
    delete_tx = %{
      "workspaceId" => context.workspace.id,
      "requestId" => Ecto.UUID.generate(),
      "deviceId" => "dev-del",
      "transactions" => [
        %{
          "clientTransactionId" => Ecto.UUID.generate(),
          "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "operations" => [
            %{
              "command" => "update",
              "pointer" => %{"table" => "block", "id" => child_page.id},
              "args" => %{"alive" => false}
            },
            %{
              "command" => "listRemove",
              "pointer" => %{"table" => "block", "id" => other_restricted.id},
              "args" => %{"id" => child_page.id}
            }
          ]
        }
      ]
    }

    assert :ok = Authz.authorize_transactions(guest, context.workspace, delete_tx)
    Backend.Operations.submit!(delete_tx, guest)
    assert Repo.get!(Backend.Blocks.Block, child_page.id).alive == false

    # 2. Including "type" in update cannot bypass embed or app-table restore checks
    secret_app =
      Blocks.create_child!(context.root, context.owner, %{type: :app, text: "Secret App"})

    {:ok, secret_app} =
      Permissions.update_resource(context.owner, secret_app, %{permissionMode: "restricted"})

    host_page = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Host"})
    other_page = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Other"})

    for scope_id <- [host_page.id, other_page.id] do
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => member.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => scope_id
        })
    end

    dead_embed =
      Blocks.create_child!(host_page, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })
      |> mark_deleted!()

    assert {:error, {:forbidden, %{capability: "share_resource"}}} =
             Authz.authorize_transactions(member, context.workspace, %{
               "transactions" => [
                 %{
                   "operations" => [
                     %{
                       "command" => "update",
                       "pointer" => %{"id" => dead_embed.id},
                       "args" => %{"alive" => true, "type" => "app_embed"}
                     }
                   ]
                 }
               ]
             })

    {:ok, app_role} =
      Permissions.create_role(context.owner, context.workspace, %{
        "name" => "Typed App Mgr",
        "capabilities" => ["view", "manage_apps"]
      })

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => app_mgr.id,
        "roleId" => app_role.id,
        "scopeType" => "workspace",
        "scopeId" => context.workspace.id
      })

    secret_table =
      Blocks.create_child!(context.root, context.owner, %{type: :table, text: "Secret Table"})

    {:ok, secret_table} =
      Permissions.update_resource(context.owner, secret_table, %{permissionMode: "restricted"})

    dead_app =
      Blocks.create_child!(host_page, context.owner, %{
        type: :app,
        properties: %{"tables" => [%{"alias" => "s", "tableId" => secret_table.id}]}
      })
      |> mark_deleted!()

    assert {:error, {:forbidden, %{capability: "edit_content"}}} =
             Authz.authorize_transactions(app_mgr, context.workspace, %{
               "transactions" => [
                 %{
                   "operations" => [
                     %{
                       "command" => "update",
                       "pointer" => %{"id" => dead_app.id},
                       "args" => %{"alive" => true, "type" => "app"}
                     }
                   ]
                 }
               ]
             })

    # 3. Moving a non-resource container (callout) holding an app_embed requires :share_resource
    callout =
      Blocks.create_child!(host_page, context.owner, %{type: :callout, text: "Callout"})

    _nested_embed =
      Blocks.create_child!(callout, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })

    # Same-page reorder of callout is still allowed
    assert :ok =
             Authz.authorize_transactions(member, context.workspace, %{
               "transactions" => [
                 %{
                   "operations" => [
                     %{
                       "command" => "listAfter",
                       "pointer" => %{"id" => host_page.id},
                       "args" => %{"id" => callout.id}
                     }
                   ]
                 }
               ]
             })

    # Moving or detaching callout to another host page is refused across all commands
    for move_op <- [
          %{
            "command" => "setParent",
            "pointer" => %{"id" => callout.id},
            "args" => %{"parentId" => other_page.id}
          },
          %{
            "command" => "listAfter",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"id" => callout.id}
          },
          %{
            "command" => "listBefore",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"id" => callout.id}
          },
          %{
            "command" => "insertChildrenAfter",
            "pointer" => %{"id" => other_page.id},
            "args" => %{"ids" => [callout.id]}
          },
          %{
            "command" => "listRemove",
            "pointer" => %{"id" => host_page.id},
            "args" => %{"id" => callout.id}
          },
          %{
            "command" => "update",
            "pointer" => %{"id" => callout.id},
            "args" => %{"parent_id" => nil}
          }
        ] do
      assert {:error, {:forbidden, %{capability: "share_resource"}}} =
               Authz.authorize_transactions(member, context.workspace, %{
                 "transactions" => [%{"operations" => [move_op]}]
               })
    end
  end

  test "EditingRequests transactions:submit blocks trimmed replay, cross-tx, intra-tx detach, and container embed bypasses",
       context do
    guest = user!(context.workspace, "e2e-guest@example.local", "guest")
    member = user!(context.workspace, "e2e-member@example.local", "member")
    app_mgr = user!(context.workspace, "e2e-app-mgr@example.local", "member")
    roles = Permissions.list_roles(context.workspace.id)
    editor = Enum.find(roles, &(&1.seed_key == "editor"))

    guest_token = session_token!(guest)
    member_token = session_token!(member)
    app_mgr_token = session_token!(app_mgr)

    page_a = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Page A"})
    page_b = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Page B"})

    for p <- [page_a, page_b] do
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => guest.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => p.id,
          "appliesToChildren" => true
        })

      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => member.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => p.id,
          "appliesToChildren" => true
        })
    end

    victim =
      Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Secret Victim"})

    {:ok, victim} =
      Permissions.update_resource(context.owner, victim, %{permissionMode: "restricted"})

    # 1. P0: Forged replay using an 8-day-old clientTransactionId trimmed by tx1 in the same batch
    device_id = "e2e-replay-dev"
    old_tx_id = Ecto.UUID.generate()

    assert {:ok, _} =
             submit_via_channel(guest_token, context.workspace.id, device_id, [
               %{
                 "clientTransactionId" => old_tx_id,
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => page_a.id},
                     "args" => %{"alive" => true}
                   }
                 ]
               }
             ])

    nine_days_ago = DateTime.add(DateTime.utc_now(), -9, :day)

    Repo.update_all(
      from(t in Backend.Operations.Transaction, where: t.client_transaction_id == ^old_tx_id),
      set: [inserted_at: nine_days_ago]
    )

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, device_id, [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => page_a.id},
                     "args" => %{"alive" => true}
                   }
                 ]
               },
               %{
                 "clientTransactionId" => old_tx_id,
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => victim.id},
                     "args" => %{"alive" => false}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, victim.id).alive == true

    # 2. P1: Cross-transaction set app_embed (empty) + update appId
    secret_app =
      Blocks.create_child!(context.root, context.owner, %{type: :app, text: "Secret App"})

    {:ok, secret_app} =
      Permissions.update_resource(context.owner, secret_app, %{permissionMode: "restricted"})

    cross_embed_id = Ecto.UUID.generate()

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-xembed", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => cross_embed_id},
                     "args" => %{
                       "id" => cross_embed_id,
                       "type" => "app_embed",
                       "parent_id" => page_a.id,
                       "properties" => %{}
                     }
                   }
                 ]
               },
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => cross_embed_id},
                     "args" => %{"properties" => %{"appId" => secret_app.id}}
                   }
                 ]
               }
             ])

    assert Repo.get(Backend.Blocks.Block, cross_embed_id) == nil

    # 3. P1: Cross-transaction set app (no tables) + update tables
    {:ok, app_role} =
      Permissions.create_role(context.owner, context.workspace, %{
        "name" => "E2E App Mgr",
        "capabilities" => ["view", "manage_apps"]
      })

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => app_mgr.id,
        "roleId" => app_role.id,
        "scopeType" => "workspace",
        "scopeId" => context.workspace.id
      })

    mgr_space = Permissions.ensure_personal_space!(context.workspace, app_mgr.id)

    secret_table =
      Blocks.create_child!(context.root, context.owner, %{type: :table, text: "Secret Table"})

    {:ok, secret_table} =
      Permissions.update_resource(context.owner, secret_table, %{permissionMode: "restricted"})

    cross_app_id = Ecto.UUID.generate()

    assert {:error, 403, _} =
             submit_via_channel(app_mgr_token, context.workspace.id, "dev-xapp", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => cross_app_id},
                     "args" => %{
                       "id" => cross_app_id,
                       "type" => "app",
                       "space_id" => mgr_space.id,
                       "properties" => %{}
                     }
                   }
                 ]
               },
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => cross_app_id},
                     "args" => %{
                       "properties" => %{
                         "tables" => [%{"alias" => "secret", "tableId" => secret_table.id}]
                       }
                     }
                   }
                 ]
               }
             ])

    assert Repo.get(Backend.Blocks.Block, cross_app_id) == nil

    # 4. P1: Cross-transaction [setParent X -> B], [listRemove B, X]
    page_x = Blocks.create_child!(page_a, context.owner, %{type: :page, text: "Page X"})

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-xdetach", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "setParent",
                     "pointer" => %{"table" => "block", "id" => page_x.id},
                     "args" => %{"parentId" => page_b.id}
                   }
                 ]
               },
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "listRemove",
                     "pointer" => %{"table" => "block", "id" => page_b.id},
                     "args" => %{"id" => page_x.id}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, page_x.id).parent_id == page_a.id

    # 5. Valid cross-transaction: create page P in tx1, create child C under P in tx2 succeeds
    new_p_id = Ecto.UUID.generate()
    new_c_id = Ecto.UUID.generate()

    assert {:ok, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-xvalid", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => new_p_id},
                     "args" => %{
                       "id" => new_p_id,
                       "type" => "page",
                       "parent_id" => page_a.id,
                       "properties" => %{}
                     }
                   }
                 ]
               },
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => new_c_id},
                     "args" => %{
                       "id" => new_c_id,
                       "type" => "page",
                       "parent_id" => new_p_id,
                       "properties" => %{}
                     }
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, new_c_id).parent_id == new_p_id

    # 6. P1: Intra-tx detach via [set N under A, listAfter A N, listRemove A N]
    new_n_id = Ecto.UUID.generate()

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-intradetach1", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => new_n_id},
                     "args" => %{
                       "id" => new_n_id,
                       "type" => "page",
                       "parent_id" => page_a.id,
                       "properties" => %{}
                     }
                   },
                   %{
                     "command" => "listAfter",
                     "pointer" => %{"table" => "block", "id" => page_a.id},
                     "args" => %{"id" => new_n_id}
                   },
                   %{
                     "command" => "listRemove",
                     "pointer" => %{"table" => "block", "id" => page_a.id},
                     "args" => %{"id" => new_n_id}
                   }
                 ]
               }
             ])

    assert Repo.get(Backend.Blocks.Block, new_n_id) == nil

    # 7. P1: Intra-tx detach via [update dead_x alive: true, listRemove A dead_x]
    dead_x =
      Blocks.create_child!(page_a, context.owner, %{type: :page, text: "Dead X"})
      |> mark_deleted!()

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-intradetach2", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => dead_x.id},
                     "args" => %{"alive" => true}
                   },
                   %{
                     "command" => "listRemove",
                     "pointer" => %{"table" => "block", "id" => page_a.id},
                     "args" => %{"id" => dead_x.id}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, dead_x.id).alive == false

    # 8. P1: Single-tx [setParent embed -> callout on same page, setParent callout -> page B]
    callout_same =
      Blocks.create_child!(page_a, context.owner, %{type: :callout, text: "Same Page Callout"})

    embed_same =
      Blocks.create_child!(page_a, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })

    assert {:error, 403, _} =
             submit_via_channel(member_token, context.workspace.id, "dev-embed-move-2step", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "setParent",
                     "pointer" => %{"table" => "block", "id" => embed_same.id},
                     "args" => %{"parentId" => callout_same.id}
                   },
                   %{
                     "command" => "setParent",
                     "pointer" => %{"table" => "block", "id" => callout_same.id},
                     "args" => %{"parentId" => page_b.id}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, embed_same.id).parent_id == page_a.id

    # 9. P1: Delete inner callout holding embed -> move outer callout -> restore inner callout
    outer_callout =
      Blocks.create_child!(page_a, context.owner, %{type: :callout, text: "Outer"})

    inner_callout =
      Blocks.create_child!(outer_callout, context.owner, %{
        type: :callout,
        text: "Inner"
      })
      |> mark_deleted!()

    nested_embed =
      Blocks.create_child!(inner_callout, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })

    assert {:ok, _} =
             submit_via_channel(member_token, context.workspace.id, "dev-outer-move", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "setParent",
                     "pointer" => %{"table" => "block", "id" => outer_callout.id},
                     "args" => %{"parentId" => page_b.id}
                   }
                 ]
               }
             ])

    assert :forbidden = Backend.Apps.open(member, secret_app.id, embed_block_id: nested_embed.id)

    assert {:error, 403, _} =
             submit_via_channel(member_token, context.workspace.id, "dev-inner-restore", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => inner_callout.id},
                     "args" => %{"alive" => true}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, inner_callout.id).alive == false
    assert :forbidden = Backend.Apps.open(member, secret_app.id, embed_block_id: nested_embed.id)

    # 10. P1: set + createTableRow sharing an ID cannot create a root page in a victim's Space
    victim_personal = Permissions.ensure_personal_space!(context.workspace, context.owner.id)

    guest_pageless_table =
      Blocks.create_child!(page_a, context.owner, %{
        type: :table,
        text: "Pageless Table",
        properties: %{"pagesEnabled" => false}
      })

    forged_root_id = Ecto.UUID.generate()

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-set-row-collide", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => forged_root_id},
                     "args" => %{
                       "id" => forged_root_id,
                       "type" => "page",
                       "parent_id" => nil,
                       "space_id" => victim_personal.id,
                       "properties" => %{}
                     }
                   },
                   %{
                     "command" => "createTableRow",
                     "pointer" => %{"table" => "block", "id" => forged_root_id},
                     "args" => %{"tableId" => guest_pageless_table.id}
                   }
                 ]
               }
             ])

    assert Repo.get(Backend.Blocks.Block, forged_root_id) == nil

    # 11. P1: Changing a restricted page's type to a non-resource block is refused
    {:ok, edit_only_role} =
      Permissions.create_role(context.owner, context.workspace, %{
        "name" => "Type Guard Edit Only",
        "capabilities" => ["view", "edit_content"]
      })

    restricted_sub =
      Blocks.create_child!(page_a, context.owner, %{type: :page, text: "Restricted Sub"})

    {:ok, restricted_sub} =
      Permissions.update_resource(context.owner, restricted_sub, %{permissionMode: "restricted"})

    type_editor = user!(context.workspace, "type-editor@example.local", "guest")
    type_editor_token = session_token!(type_editor)

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => type_editor.id,
        "roleId" => edit_only_role.id,
        "scopeType" => "resource",
        "scopeId" => restricted_sub.id
      })

    assert {:error, 403, _} =
             submit_via_channel(type_editor_token, context.workspace.id, "dev-retype-page", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => restricted_sub.id},
                     "args" => %{"type" => "callout"}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, restricted_sub.id).type == :page

    # Defense-in-depth in Apply also refuses resource <-> non-resource type changes
    assert_raise ArgumentError, ~r/resource block's type/, fn ->
      Backend.Operations.Apply.apply!(context.workspace.id, context.owner.id, %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => restricted_sub.id},
        "args" => %{"type" => "callout"}
      })
    end

    # 12. P1: Changing a callout holding an app_embed to a page is also refused
    embed_holder =
      Blocks.create_child!(page_a, context.owner, %{type: :callout, text: "Embed Holder"})

    _held_embed =
      Blocks.create_child!(embed_holder, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })

    assert {:error, 403, _} =
             submit_via_channel(member_token, context.workspace.id, "dev-retype-callout", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => embed_holder.id},
                     "args" => %{"type" => "page"}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, embed_holder.id).type == :callout

    # 13. P3: Fresh cache is guaranteed even inside an outer Authz.with_cache
    outer_cache_result =
      Authz.with_cache(fn ->
        _warm = Authz.can?(member, :edit_content, embed_same)

        submit_via_channel(member_token, context.workspace.id, "dev-outer-cache-embed", [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "operations" => [
              %{
                "command" => "setParent",
                "pointer" => %{"table" => "block", "id" => embed_same.id},
                "args" => %{"parentId" => callout_same.id}
              },
              %{
                "command" => "setParent",
                "pointer" => %{"table" => "block", "id" => callout_same.id},
                "args" => %{"parentId" => page_b.id}
              }
            ]
          }
        ])
      end)

    assert {:error, 403, _} = outer_cache_result
    assert Repo.get!(Backend.Blocks.Block, embed_same.id).parent_id == page_a.id
  end

  test "PageWrites swaps nested blocks P > X > Y -> P > Y > X for both UUID sort orders",
       context do
    # Swap twice so both `x.id < y.id` and `x.id > y.id` directions are exercised deterministically.
    p = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Swap Root"})
    x = Blocks.create_child!(p, context.owner, %{type: :callout, text: "First"})
    y = Blocks.create_child!(x, context.owner, %{type: :callout, text: "Second"})

    for {top, bottom} <- [{y, x}, {x, y}] do
      p_now = Repo.get!(Backend.Blocks.Block, p.id)
      top_now = Repo.get!(Backend.Blocks.Block, top.id)
      bottom_now = Repo.get!(Backend.Blocks.Block, bottom.id)

      targets = %{
        p.id =>
          Backend.Activities.content(p_now)
          |> Map.put("children", [top.id]),
        top.id =>
          Backend.Activities.content(top_now)
          |> Map.put("parent_id", p.id)
          |> Map.put("children", [bottom.id]),
        bottom.id =>
          Backend.Activities.content(bottom_now)
          |> Map.put("parent_id", top.id)
          |> Map.put("children", [])
      }

      ops = Backend.PageWrites.operations(context.workspace.id, targets)

      assert {:ok, _tx} =
               Backend.PageWrites.submit(context.owner, context.workspace.id, ops, "dev-swap")

      assert Repo.get!(Backend.Blocks.Block, top.id).parent_id == p.id
      assert Repo.get!(Backend.Blocks.Block, bottom.id).parent_id == top.id
    end
  end

  test "duplicateTableRow, children injection, non-boolean alive, and createTableRow+child enforce permissions",
       context do
    guest = user!(context.workspace, "dup-guest@example.local", "guest")
    guest_token = session_token!(guest)
    roles = Permissions.list_roles(context.workspace.id)
    editor = Enum.find(roles, &(&1.seed_key == "editor"))

    table = Blocks.create_child!(context.root, context.owner, %{type: :table, text: "Work Table"})

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => editor.id,
        "scopeType" => "resource",
        "scopeId" => table.id
      })

    # 1. P1: duplicateTableRow refuses duplicating a restricted row the guest cannot view
    secret_row =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "Secret Row"
      })

    secret_row_page = Repo.get!(Backend.Blocks.Block, secret_row.id)

    {:ok, _} =
      Permissions.update_resource(context.owner, secret_row_page, %{permissionMode: "restricted"})

    dup_secret_id = Ecto.UUID.generate()

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-restricted", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => dup_secret_id},
                     "args" => %{"tableId" => table.id, "sourceRowId" => secret_row.id}
                   }
                 ]
               }
             ])

    assert Repo.get(Backend.Blocks.Block, dup_secret_id) == nil

    # 2. P1: duplicateTableRow refuses cloning a viewable row containing a restricted subpage or restricted app_embed
    row_with_secret_child =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "Open Row"
      })

    row_page = Repo.get!(Backend.Blocks.Block, row_with_secret_child.id)

    secret_sub =
      Blocks.create_child!(row_page, context.owner, %{type: :page, text: "Hidden Subpage"})

    {:ok, _} =
      Permissions.update_resource(context.owner, secret_sub, %{permissionMode: "restricted"})

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-subpage", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => Ecto.UUID.generate()},
                     "args" => %{
                       "tableId" => table.id,
                       "sourceRowId" => row_with_secret_child.id
                     }
                   }
                 ]
               }
             ])

    secret_app =
      Blocks.create_child!(context.root, context.owner, %{type: :app, text: "Dup Secret App"})

    {:ok, secret_app} =
      Permissions.update_resource(context.owner, secret_app, %{permissionMode: "restricted"})

    row_with_embed =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "Embed Row"
      })

    row_embed_page = Repo.get!(Backend.Blocks.Block, row_with_embed.id)

    _row_embed =
      Blocks.create_child!(row_embed_page, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-embed", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => Ecto.UUID.generate()},
                     "args" => %{"tableId" => table.id, "sourceRowId" => row_with_embed.id}
                   }
                 ]
               }
             ])

    # 3. P1: children injection via update or set is refused and rolled back
    my_row =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "Guest Row"
      })

    victim_page =
      Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Victim Page"})

    {:ok, victim_page} =
      Permissions.update_resource(context.owner, victim_page, %{permissionMode: "restricted"})

    victim_text =
      Blocks.create_child!(victim_page, context.owner, %{type: :text, text: "VICTIM TEXT"})

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-children-inject", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => my_row.id},
                     "args" => %{"children" => [victim_text.id]}
                   }
                 ]
               }
             ])

    refute victim_text.id in Repo.get!(Backend.Blocks.Block, my_row.id).children

    # 4. P1: non-boolean alive ("false" / "true") is rejected in Authz and Apply
    {:ok, edit_only_role} =
      Permissions.create_role(context.owner, context.workspace, %{
        "name" => "Alive Edit Only",
        "capabilities" => ["view", "edit_content"]
      })

    edit_only = user!(context.workspace, "alive-edit-only@example.local", "guest")
    edit_only_token = session_token!(edit_only)
    target_page = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Alive"})

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => edit_only.id,
        "roleId" => edit_only_role.id,
        "scopeType" => "resource",
        "scopeId" => target_page.id
      })

    assert {:error, 403, _} =
             submit_via_channel(edit_only_token, context.workspace.id, "dev-alive-str-false", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => target_page.id},
                     "args" => %{"alive" => "false"}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, target_page.id).alive == true

    dead_embed =
      Blocks.create_child!(target_page, context.owner, %{
        type: :app_embed,
        properties: %{"appId" => secret_app.id}
      })
      |> mark_deleted!()

    assert {:error, 403, _} =
             submit_via_channel(edit_only_token, context.workspace.id, "dev-alive-str-true", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => dead_embed.id},
                     "args" => %{"alive" => "true"}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, dead_embed.id).alive == false

    assert_raise ArgumentError, ~r/alive must be a boolean/, fn ->
      Backend.Operations.Apply.apply!(context.workspace.id, context.owner.id, %{
        "command" => "update",
        "pointer" => %{"table" => "block", "id" => target_page.id},
        "args" => %{"alive" => "false"}
      })
    end

    # 5. P2: Creating a new table row and its first child block in one transaction still works
    new_row_id = Ecto.UUID.generate()
    first_block_id = Ecto.UUID.generate()

    assert {:ok, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-row-and-child", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "createTableRow",
                     "pointer" => %{"table" => "block", "id" => new_row_id},
                     "args" => %{"tableId" => table.id}
                   },
                   %{
                     "command" => "set",
                     "pointer" => %{"table" => "block", "id" => first_block_id},
                     "args" => %{
                       "id" => first_block_id,
                       "type" => "text",
                       "parent_id" => new_row_id,
                       "properties" => %{}
                     }
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, first_block_id).parent_id == new_row_id
  end

  test "PageWrites handles partial-target deep swaps and nested new blocks regardless of UUID order",
       context do
    # Partial-target swap: P > [X > Z > V > U, A > B] -> P > A > B > Z > V > U > X
    # with V and A unlisted in `targets`.
    p = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Deep Root"})
    x = Blocks.create_child!(p, context.owner, %{type: :callout, text: "X"})
    z = Blocks.create_child!(x, context.owner, %{type: :callout, text: "Z"})
    v = Blocks.create_child!(z, context.owner, %{type: :callout, text: "V"})
    u = Blocks.create_child!(v, context.owner, %{type: :callout, text: "U"})
    a = Blocks.create_child!(p, context.owner, %{type: :callout, text: "A"})
    b = Blocks.create_child!(a, context.owner, %{type: :callout, text: "B"})

    partial_targets = %{
      p.id =>
        Backend.Activities.content(Repo.get!(Backend.Blocks.Block, p.id))
        |> Map.put("children", [a.id]),
      b.id =>
        Backend.Activities.content(Repo.get!(Backend.Blocks.Block, b.id))
        |> Map.put("children", [z.id]),
      z.id =>
        Backend.Activities.content(Repo.get!(Backend.Blocks.Block, z.id))
        |> Map.put("parent_id", b.id),
      u.id =>
        Backend.Activities.content(Repo.get!(Backend.Blocks.Block, u.id))
        |> Map.put("children", [x.id]),
      x.id =>
        Backend.Activities.content(Repo.get!(Backend.Blocks.Block, x.id))
        |> Map.put("parent_id", u.id)
        |> Map.put("children", [])
    }

    ops = Backend.PageWrites.operations(context.workspace.id, partial_targets)

    assert {:ok, _tx} =
             Backend.PageWrites.submit(context.owner, context.workspace.id, ops, "dev-deep-swap")

    assert Repo.get!(Backend.Blocks.Block, z.id).parent_id == b.id
    assert Repo.get!(Backend.Blocks.Block, x.id).parent_id == u.id

    # Nested new blocks where child UUID sorts before parent UUID
    {child_id, parent_id} =
      case Enum.sort([Ecto.UUID.generate(), Ecto.UUID.generate()]) do
        [smaller, larger] -> {smaller, larger}
      end

    nested_new_targets = %{
      p.id =>
        Backend.Activities.content(Repo.get!(Backend.Blocks.Block, p.id))
        |> Map.put("children", [a.id, parent_id]),
      parent_id => %{
        "type" => "callout",
        "alive" => true,
        "parent_id" => p.id,
        "children" => [child_id],
        "properties" => %{},
        "text_spans" => [%{"insert" => "New Parent"}]
      },
      child_id => %{
        "type" => "text",
        "alive" => true,
        "parent_id" => parent_id,
        "children" => [],
        "properties" => %{},
        "text_spans" => [%{"insert" => "New Child"}]
      }
    }

    nested_ops = Backend.PageWrites.operations(context.workspace.id, nested_new_targets)

    assert {:ok, _tx} =
             Backend.PageWrites.submit(
               context.owner,
               context.workspace.id,
               nested_ops,
               "dev-nested-new"
             )

    assert Repo.get!(Backend.Blocks.Block, parent_id).parent_id == p.id
    assert Repo.get!(Backend.Blocks.Block, child_id).parent_id == parent_id
  end

  test "duplicateTableRow rejects mixed batches and viewer-only restricted row duplicates, while PageHistory.restore handles moved/purged/branch subpages",
       context do
    guest = user!(context.workspace, "dup-batch-guest@example.local", "guest")
    guest_token = session_token!(guest)
    roles = Permissions.list_roles(context.workspace.id)
    editor = Enum.find(roles, &(&1.seed_key == "editor"))
    viewer = Enum.find(roles, &(&1.seed_key == "viewer"))

    table =
      Blocks.create_child!(context.root, context.owner, %{type: :table, text: "Batch Table"})

    page_a = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Open A"})

    hidden =
      Blocks.create_child!(page_a, context.owner, %{type: :page, text: "HIDDEN"})

    {:ok, _} =
      Permissions.update_resource(context.owner, hidden, %{permissionMode: "restricted"})

    for scope <- [table, page_a] do
      {:ok, _} =
        Permissions.create_binding(context.owner, context.workspace, %{
          "principalType" => "user",
          "principalId" => guest.id,
          "roleId" => editor.id,
          "scopeType" => "resource",
          "scopeId" => scope.id
        })
    end

    my_row =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "My Row"
      })

    my_row_page = Repo.get!(Backend.Blocks.Block, my_row.id)

    # 1. P1: Batching [setParent page_a -> my_row, duplicateTableRow] is refused
    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-mix-move", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "setParent",
                     "pointer" => %{"table" => "block", "id" => page_a.id},
                     "args" => %{"parentId" => my_row.id}
                   },
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => Ecto.UUID.generate()},
                     "args" => %{"tableId" => table.id, "sourceRowId" => my_row.id}
                   }
                 ]
               }
             ])

    # 2. P1: Batching [update dead_a alive: true, duplicateTableRow] is refused
    dead_a =
      Blocks.create_child!(my_row_page, context.owner, %{type: :page, text: "Dead A"})
      |> mark_deleted!()

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => editor.id,
        "scopeType" => "resource",
        "scopeId" => dead_a.id
      })

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-mix-revive", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => dead_a.id},
                     "args" => %{"alive" => true}
                   },
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => Ecto.UUID.generate()},
                     "args" => %{"tableId" => table.id, "sourceRowId" => my_row.id}
                   }
                 ]
               }
             ])

    # 3. P2: Duplicating a restricted row with only Viewer access (no :share_resource) is refused
    restricted_row =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "Restricted Row"
      })

    restricted_row_page = Repo.get!(Backend.Blocks.Block, restricted_row.id)

    {:ok, _} =
      Permissions.update_resource(context.owner, restricted_row_page, %{
        permissionMode: "restricted"
      })

    {:ok, _} =
      Permissions.create_binding(context.owner, context.workspace, %{
        "principalType" => "user",
        "principalId" => guest.id,
        "roleId" => viewer.id,
        "scopeType" => "resource",
        "scopeId" => restricted_row.id
      })

    assert {:error, 403, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-viewer-restricted", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => Ecto.UUID.generate()},
                     "args" => %{"tableId" => table.id, "sourceRowId" => restricted_row.id}
                   }
                 ]
               }
             ])

    # Duplicating multiple normal rows together in one transaction still works
    normal_row =
      Backend.Tables.create_row!(context.workspace.id, context.owner.id, Ecto.UUID.generate(), %{
        "tableId" => table.id,
        "title" => "Normal Row"
      })

    copy1_id = Ecto.UUID.generate()
    copy2_id = Ecto.UUID.generate()

    assert {:ok, _} =
             submit_via_channel(guest_token, context.workspace.id, "dev-dup-multi", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => copy1_id},
                     "args" => %{"tableId" => table.id, "sourceRowId" => normal_row.id}
                   },
                   %{
                     "command" => "duplicateTableRow",
                     "pointer" => %{"table" => "block", "id" => copy2_id},
                     "args" => %{"tableId" => table.id, "sourceRowId" => normal_row.id}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, copy1_id).alive == true
    assert Repo.get!(Backend.Blocks.Block, copy2_id).alive == true

    # 4. P1 (regression): PageHistory.restore succeeds after moving a subpage, purging a subpage,
    #    and restoring a branch page whose copied callout listed a subpage
    owner_token = session_token!(context.owner)
    host = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Restore Host"})
    dest = Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Move Dest"})

    sub_moved = Blocks.create_child!(host, context.owner, %{type: :page, text: "Moved Sub"})
    sub_purged = Blocks.create_child!(host, context.owner, %{type: :page, text: "Purged Sub"})
    note = Blocks.create_child!(host, context.owner, %{type: :text, text: "Original Note"})

    # Record initial snapshot point before moving/purging subpages and editing `note`
    at_before = DateTime.utc_now()
    Process.sleep(10)

    # Move `sub_moved` to `dest` and soft-delete + permanently delete `sub_purged`, and edit `host`
    assert {:ok, _} =
             submit_via_channel(owner_token, context.workspace.id, "dev-hist-move", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "listRemove",
                     "pointer" => %{"table" => "block", "id" => host.id},
                     "args" => %{"id" => sub_moved.id}
                   },
                   %{
                     "command" => "setParent",
                     "pointer" => %{"table" => "block", "id" => sub_moved.id},
                     "args" => %{"parentId" => dest.id}
                   },
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => sub_purged.id},
                     "args" => %{"alive" => false}
                   },
                   %{
                     "command" => "listRemove",
                     "pointer" => %{"table" => "block", "id" => host.id},
                     "args" => %{"id" => sub_purged.id}
                   },
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => note.id},
                     "args" => %{"type" => "callout"}
                   }
                 ]
               }
             ])

    assert {:ok, _} =
             Backend.Trash.permanently_delete_block(
               context.owner,
               context.workspace,
               sub_purged.id
             )

    assert {:ok, _tx} =
             Backend.PageHistory.restore(
               context.owner,
               Repo.get!(Backend.Blocks.Block, host.id),
               at_before
             )

    assert Repo.get!(Backend.Blocks.Block, note.id).type == :text
    refute sub_moved.id in Repo.get!(Backend.Blocks.Block, host.id).children
    refute sub_purged.id in Repo.get!(Backend.Blocks.Block, host.id).children

    # Branch page restore when a copied callout listed an original subpage that was removed in the branch
    branch_host =
      Blocks.create_child!(context.root, context.owner, %{type: :page, text: "Branch Host"})

    callout = Blocks.create_child!(branch_host, context.owner, %{type: :callout, text: "Box"})
    sub_in_callout = Blocks.create_child!(callout, context.owner, %{type: :page, text: "Box Sub"})

    branch = Backend.Branches.create!(context.owner, branch_host, "Test Branch")
    branch_page = Repo.get!(Backend.Blocks.Block, branch.branch_page_id)
    copied_callout_id = Map.fetch!(branch.block_ids, callout.id)

    at_branch_start = DateTime.utc_now()
    Process.sleep(10)

    assert {:ok, _} =
             submit_via_channel(owner_token, context.workspace.id, "dev-branch-edit", [
               %{
                 "clientTransactionId" => Ecto.UUID.generate(),
                 "clientCreatedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "operations" => [
                   %{
                     "command" => "update",
                     "pointer" => %{"table" => "block", "id" => copied_callout_id},
                     "args" => %{"children" => []}
                   }
                 ]
               }
             ])

    assert Repo.get!(Backend.Blocks.Block, copied_callout_id).children == []

    assert {:ok, _tx} =
             Backend.PageHistory.restore(
               context.owner,
               Repo.get!(Backend.Blocks.Block, branch_page.id),
               at_branch_start
             )

    assert sub_in_callout.id in Repo.get!(Backend.Blocks.Block, copied_callout_id).children
  end

  defp mark_deleted!(block) do
    Repo.update_all(
      from(b in Backend.Blocks.Block, where: b.id == ^block.id),
      set: [alive: false]
    )

    Repo.get!(Backend.Blocks.Block, block.id)
  end

  defp submit_via_channel(token, workspace_id, device_id, transactions) do
    BackendWeb.EditingRequests.run(
      "transactions:submit",
      %{
        "workspaceId" => workspace_id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => device_id,
        "transactions" => transactions
      },
      token
    )
  end

  defp session_token!(user) do
    identity =
      Repo.one!(
        from i in Backend.Accounts.AuthIdentity,
          where: i.workspace_user_id == ^user.id,
          limit: 1
      )

    Accounts.generate_workspace_session(user, identity.id)
  end

  defp set_payload(id, space_id) do
    %{
      "transactions" => [
        %{
          "operations" => [
            %{
              "command" => "set",
              "pointer" => %{"id" => id},
              "args" => %{"id" => id, "type" => "page", "space_id" => space_id}
            }
          ]
        }
      ]
    }
  end

  defp user!(workspace, email, account_type) do
    {:ok, {user, _identity}} =
      Accounts.register_workspace_user(workspace, %{
        name: "Authz User",
        email: email,
        password: "very-secure-password",
        account_type: account_type
      })

    user
  end
end
