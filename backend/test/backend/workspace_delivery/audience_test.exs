defmodule Backend.WorkspaceDelivery.AudienceTest do
  use BackendWeb.ConnCase

  import Ecto.Query

  alias Backend.{Messages, Permissions, Repo}
  alias Backend.Messages.Conversation
  alias Backend.WorkspaceDelivery.{Audience, Projector}

  setup %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    members =
      for _ <- 1..3 do
        register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"}).user
      end

    guests =
      for _ <- 1..3 do
        register_and_log_in_user(build_conn(), %{workspace: workspace, role: "guest"}).user
      end

    {:ok, channel} = Messages.create_channel(owner, workspace.id)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    # The first guest sees the channel through a group, the others don't see it.
    {:ok, group} = Permissions.create_group(owner, workspace, %{name: "Readers"})
    {:ok, _} = Permissions.add_group_member(owner, group, hd(guests).id)

    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "group",
        principalId: group.id,
        roleId: viewer.id,
        scopeType: "space",
        scopeId: channel.space_id
      })

    audience =
      Enum.reduce(
        [owner | members ++ guests],
        Audience.new(workspace.id),
        &Audience.add_user(&2, &1)
      )

    %{
      owner: owner,
      members: members,
      guests: guests,
      channel: channel,
      audience: audience,
      viewers: MapSet.new([owner.id, hd(guests).id | Enum.map(members, & &1.id)])
    }
  end

  test "a conversation's events are for those who can see it", context do
    %{owner: owner, channel: channel, audience: audience, viewers: viewers} = context

    event = post_message(owner, channel)
    assert {^viewers, audience} = recipients(audience, event, Projector.prepare(event))

    # Kept: no query for the next message besides preparing it.
    event = post_message(owner, channel)
    prepared = Projector.prepare(event)
    queries = count_queries()
    assert {^viewers, _} = recipients(audience, event, prepared)
    assert queries.() == 0
  end

  test "after an authorization event, all users load in a fixed number of queries", context do
    %{owner: owner, channel: channel, audience: audience, viewers: viewers} = context

    event = post_message(owner, channel)
    {^viewers, audience} = recipients(audience, event, Projector.prepare(event))

    event = post_message(owner, channel)
    prepared = Projector.prepare(event)
    audience = Audience.invalidate(audience)
    queries = count_queries()
    assert {^viewers, _} = recipients(audience, event, prepared)
    # The workspace's roles and bindings, the memberships, the groups.
    assert queries.() == 4
  end

  test "access is checked again when what decides it changed", context do
    %{owner: owner, guests: [reader | _], channel: channel, audience: audience} = context

    event = post_message(owner, channel)
    {viewers, audience} = recipients(audience, event, Projector.prepare(event))
    assert reader.id in viewers

    # Restricted: the space's grant no longer applies, though no authorization event came yet.
    Repo.update_all(from(c in Conversation, where: c.id == ^channel.id),
      set: [permission_mode: "restricted"]
    )

    event = post_message(owner, channel)
    {viewers, _} = recipients(audience, event, Projector.prepare(event))
    refute reader.id in viewers
  end

  test "a user who comes online is checked too, and one who left isn't", context do
    %{owner: owner, members: [member | _], channel: channel, audience: audience} = context

    audience = Audience.remove_user(audience, member.id)
    event = post_message(owner, channel)
    {viewers, audience} = recipients(audience, event, Projector.prepare(event))
    refute member.id in viewers

    audience = Audience.add_user(audience, member)
    event = post_message(owner, channel)
    {viewers, _} = recipients(audience, event, Projector.prepare(event))
    assert member.id in viewers
  end

  test "a page edit is for those who can see a changed page, with only what they can see",
       context do
    %{owner: owner, members: [member | _], guests: [_reader, outsider | _]} = context
    workspace = Repo.get!(Backend.Workspaces.Workspace, owner.workspace_id)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Shared")
    private = insert_block!(page, :page, permission_mode: "restricted")
    text = insert_block!(private, :text)

    event = page_edit(owner, [page.id, text.id])
    prepared = Projector.prepare(event)
    {recipients, audience} = Audience.recipients(context.audience, event, prepared)

    assert recipients[owner.id] == MapSet.new([page.id, private.id])
    assert recipients[member.id] == MapSet.new([page.id])
    refute Map.has_key?(recipients, outsider.id)

    assert {:deliver, %{data: %{pageIds: [page_id]}}} =
             Projector.project(
               event,
               member,
               Projector.for_session(prepared, recipients[member.id])
             )

    assert page_id == page.id

    # Kept: nothing to read again for the next edit.
    prepared = Projector.prepare(event)
    queries = count_queries()
    assert {^recipients, _} = Audience.recipients(audience, event, prepared)
    assert queries.() == 0

    # Their own sections reach users who see none of the pages, too.
    event = %{
      page_edit(outsider, [private.id])
      | data: %{"blockIds" => [private.id], "sectionsChanged" => true}
    }

    {recipients, _} = Audience.recipients(audience, event, Projector.prepare(event))
    assert recipients[outsider.id] == MapSet.new()
  end

  test "a sidebar change gives every online user what they see of it, with their capabilities",
       context do
    %{owner: owner, members: [member, other | _], guests: [reader, outsider | _]} = context
    workspace = Repo.get!(Backend.Workspaces.Workspace, owner.workspace_id)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Shared")
    private = insert_block!(page, :page, permission_mode: "restricted")
    blocks = [page, private]
    resources = Backend.Authz.block_resources(blocks)
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    share = fn user, block ->
      {:ok, binding} =
        Permissions.create_binding(owner, workspace, %{
          principalType: "user",
          principalId: user.id,
          roleId: viewer.id,
          scopeType: "resource",
          scopeId: block.id
        })

      binding
    end

    # Every member has a page of their own shared with them: elsewhere, so not a reason to
    # answer them apart here.
    for user <- context.members do
      share.(user, insert_block!(page, :page, permission_mode: "restricted"))
    end

    # Every online user together.
    queries = count_queries()
    {plan, audience} = Audience.page_access(context.audience, blocks, resources)
    assert queries.() == 4

    assert sees(plan, audience, owner) == %{
             page.id => mask(owner, page),
             private.id => mask(owner, private)
           }

    assert sees(plan, audience, member) == %{page.id => mask(member, page)}
    assert sees(plan, audience, outsider) == %{}
    assert sees(plan, audience, reader) == %{page.id => mask(reader, page)}
    # Members see what their account type does: their own shares are elsewhere. The guest the
    # Space is shared with sees more.
    member_ids = MapSet.new(context.members, & &1.id)
    refute Enum.any?(Map.keys(plan.users), &MapSet.member?(member_ids, &1))
    assert Map.has_key?(plan.users, reader.id)

    # Nothing to read for the next change: the users are loaded.
    queries = count_queries()
    assert {^plan, audience} = Audience.page_access(audience, blocks, resources)
    assert queries.() == 0

    # A share: only it is read, the member gets their new answer.
    binding = share.(member, private)
    queries = count_queries()

    {plan, audience} =
      Audience.page_access(
        Audience.grants_changed(audience, %{users: [], bindings: [binding.id]}),
        blocks,
        resources
      )

    # The roles and the binding.
    assert queries.() == 2

    assert sees(plan, audience, member) == %{
             page.id => mask(member, page),
             private.id => mask(member, private)
           }

    assert sees(plan, audience, other) == %{page.id => mask(other, page)}
    assert Map.has_key?(plan.users, member.id)
    refute Map.has_key?(plan.users, other.id)

    # A user comes online: only they are read.
    newcomer =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"}).user

    queries = count_queries()

    {plan, audience} =
      Audience.page_access(Audience.add_user(audience, newcomer), blocks, resources)

    assert queries.() == 2
    assert sees(plan, audience, newcomer) == %{page.id => mask(newcomer, page)}
  end

  test "a share tells only whom it is for that their grants changed", context do
    %{owner: owner, members: [member | _], guests: [reader | _]} = context
    workspace = Repo.get!(Backend.Workspaces.Workspace, owner.workspace_id)
    page = Backend.Blocks.create_root_page!(workspace, owner, "Shared")
    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    [group] =
      Repo.all(from g in Backend.Permissions.Group, where: g.workspace_id == ^workspace.id)

    recipients_of = fn ->
      event =
        Repo.one(
          from e in Backend.Events.Event,
            where: e.workspace_id == ^workspace.id,
            order_by: [desc: e.inserted_at, desc: e.id],
            limit: 1
        )

      {recipients, _} = Audience.recipients(context.audience, event, Projector.prepare(event))
      recipients
    end

    share = fn type, id ->
      {:ok, _} =
        Permissions.create_binding(owner, workspace, %{
          principalType: type,
          principalId: id,
          roleId: viewer.id,
          scopeType: "resource",
          scopeId: page.id
        })
    end

    share.("user", member.id)
    assert recipients_of.() == %{member.id => true}

    # Through a group: its members.
    share.("group", group.id)
    assert recipients_of.() == %{reader.id => true}

    {:ok, _} = Permissions.remove_group_member(owner, group, reader.id)
    assert recipients_of.() == %{reader.id => true}

    # For every member: everyone.
    {:ok, _} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "workspace_members",
        principalId: workspace.id,
        roleId: Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "editor").id,
        scopeType: "resource",
        scopeId: page.id
      })

    assert recipients_of.() == :all
  end

  test "grant changes say whose groups changed", context do
    %{owner: owner, guests: [reader | _]} = context
    workspace = Repo.get!(Backend.Workspaces.Workspace, owner.workspace_id)

    [group] =
      Repo.all(from g in Backend.Permissions.Group, where: g.workspace_id == ^workspace.id)

    {count, _} = Backend.PageSync.access_changes_since(workspace.id, nil)

    {:ok, _} = Permissions.remove_group_member(owner, group, reader.id)

    assert {count, %{users: [user_id]}} =
             Backend.PageSync.access_changes_since(workspace.id, count)

    assert user_id == reader.id

    viewer = Repo.get_by!(Permissions.Role, workspace_id: workspace.id, seed_key: "viewer")

    {:ok, binding} =
      Permissions.create_binding(owner, workspace, %{
        principalType: "user",
        principalId: reader.id,
        roleId: viewer.id,
        scopeType: "space",
        scopeId: Backend.Permissions.ensure_bootstrapped!(workspace).id
      })

    # Only the binding changed.
    binding_id = binding.id

    assert {count, %{users: [], bindings: [^binding_id]}} =
             Backend.PageSync.access_changes_since(workspace.id, count)

    assert {^count, :none} = Backend.PageSync.access_changes_since(workspace.id, count)

    # Changes no longer kept: anyone may have changed.
    Repo.query!("DELETE FROM workspace_access_changes WHERE workspace_id = $1", [
      Ecto.UUID.dump!(workspace.id)
    ])

    assert {^count, %{users: :all, bindings: :all}} =
             Backend.PageSync.access_changes_since(workspace.id, count - 1)
  end

  # What the user sees in the plan: their account type's, and where they see more, theirs.
  defp sees(plan, audience, user) do
    defaults = Map.get(plan.defaults, Audience.account_type(audience, user.id), [])

    Map.merge(
      Map.new(defaults, fn {block, mask} -> {block.id, mask} end),
      Map.new(Map.get(plan.users, user.id, []), fn {block, mask} -> {block.id, mask} end)
    )
  end

  defp mask(user, block),
    do:
      Backend.Authz.with_fresh_cache(fn ->
        Backend.Authz.effective_capability_mask(user, block)
      end)

  defp insert_block!(parent, type, attrs \\ []) do
    Repo.insert!(
      Backend.Blocks.Block.system_changeset(
        %Backend.Blocks.Block{},
        Map.merge(
          %{
            workspace_id: parent.workspace_id,
            space_id: parent.space_id,
            parent_id: parent.id,
            type: type,
            alive: true,
            children: [],
            properties: %{},
            created_by: parent.created_by,
            updated_by: parent.created_by
          },
          Map.new(attrs)
        )
      )
    )
  end

  test "an agent session's events are for who started it and, in a team session, those who can see its page or the agent",
       context do
    %{owner: owner, members: [member | _], guests: [_reader, outsider, other]} = context
    workspace = Repo.get!(Backend.Workspaces.Workspace, owner.workspace_id)
    {:ok, agent} = Backend.Agents.create_agent(owner, "Agent")
    page = Backend.Blocks.create_root_page!(workspace, owner, "Shared")

    session =
      Repo.insert!(%Backend.Agents.Session{
        workspace_id: workspace.id,
        agent_id: agent.id,
        started_by: outsider.id,
        page_id: page.id,
        state: "idle",
        title: "Work",
        visibility: "team"
      })

    activity = %Backend.Agents.Activity{
      id: Ecto.UUID.generate(),
      session_id: session.id,
      position: 1,
      turn: 1,
      kind: "user_message",
      status: "completed",
      data: %{"text" => "hi"}
    }

    Repo.insert!(activity)

    for {type, subject_id} <- [
          {"agent_session.updated", session.id},
          {"agent_activity.updated", activity.id}
        ] do
      event = agent_event(workspace, type, subject_id, session.id)
      prepared = Projector.prepare(event)
      {viewers, _} = recipients(context.audience, event, prepared)

      # The outsider can't see the page, but started the session.
      assert MapSet.subset?(MapSet.new([owner.id, member.id, outsider.id]), viewers)
      refute other.id in viewers

      # Encoded once for all of them.
      assert {%{type: ^type, data: data}, _bytes} = Projector.shared_projection(event, prepared)
      data = Jason.decode!(Jason.encode!(data))

      if type == "agent_activity.updated",
        do: assert(%{"sessionId" => _, "activity" => %{"id" => _}} = data),
        else: assert(%{"session" => %{"title" => "Work"}} = data)
    end

    # Private, only for who started it.
    Repo.update_all(from(s in Backend.Agents.Session, where: s.id == ^session.id),
      set: [visibility: "private"]
    )

    event = agent_event(workspace, "agent_session.updated", session.id, session.id)
    assert {viewers, _} = recipients(context.audience, event, Projector.prepare(event))
    assert viewers == MapSet.new([outsider.id])

    # Without a page too.
    Repo.update_all(from(s in Backend.Agents.Session, where: s.id == ^session.id),
      set: [page_id: nil]
    )

    event = agent_event(workspace, "agent_session.updated", session.id, session.id)
    assert {viewers, _} = recipients(context.audience, event, Projector.prepare(event))
    assert viewers == MapSet.new([outsider.id])

    # A team session: also for those who can see the agent's page, here its owner's own.
    Repo.update_all(from(s in Backend.Agents.Session, where: s.id == ^session.id),
      set: [visibility: "team"]
    )

    event = agent_event(workspace, "agent_session.updated", session.id, session.id)
    assert {viewers, _} = recipients(context.audience, event, Projector.prepare(event))
    assert viewers == MapSet.new([outsider.id, owner.id])
  end

  defp agent_event(workspace, type, subject_id, session_id) do
    %Backend.Events.Event{
      id: Ecto.UUID.generate(),
      workspace_id: workspace.id,
      sequence: 1,
      type: type,
      schema_version: 1,
      subject_id: subject_id,
      data: %{"sessionId" => session_id}
    }
  end

  defp page_edit(actor, block_ids) do
    %Backend.Events.Event{
      id: Ecto.UUID.generate(),
      workspace_id: actor.workspace_id,
      sequence: 1,
      type: "transaction.committed",
      schema_version: 1,
      actor_id: actor.id,
      data: %{"blockIds" => block_ids, "contentChanged" => true}
    }
  end

  defp post_message(user, channel) do
    {:ok, {_message, event}} = Messages.create_message_with_event(user, channel.id, %{body: "hi"})
    event
  end

  defp recipients(audience, event, prepared) do
    {recipients, audience} = Audience.recipients(audience, event, prepared)
    {recipients |> Map.keys() |> MapSet.new(), audience}
  end

  # The test's own queries: delivery processes of other tests may run meanwhile.
  defp count_queries do
    counter = :counters.new(1, [])
    handler = "audience-test-#{System.unique_integer([:positive])}"
    test = self()

    :telemetry.attach(
      handler,
      [:backend, :repo, :query],
      fn _, _, _, _ -> if self() == test, do: :counters.add(counter, 1, 1) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    fn -> :counters.get(counter, 1) end
  end
end
