defmodule Backend.EventsTest do
  use BackendWeb.ConnCase

  import Ecto.Query

  alias Backend.{Events, Messages, Repo}
  alias Backend.Events.{DeliveryState, Event}
  alias Backend.WorkspaceDelivery.Store

  test "writers append unnumbered events; the owner numbers them in order", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)

    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, message} = Messages.create_message(user, channel.id, %{body: "hello"})
    {:ok, _deleted_message} = Messages.delete_message(user, channel.id, message.id)

    assert Events.list_after(workspace.id, 0) == []
    assert Events.latest_sequence(workspace.id) == 0
    assert [nil, nil, nil] = Enum.map(events(workspace.id), & &1.sequence)

    number_all!(workspace.id)

    assert [conversation_event, created_event, deleted_event] =
             Events.list_after(workspace.id, 0)

    assert conversation_event.sequence == 1
    assert conversation_event.type == "conversation.created"
    assert conversation_event.subject_type == "conversation"
    assert conversation_event.subject_id == channel.id

    assert created_event.sequence == 2
    assert created_event.type == "message.created"
    assert created_event.actor_id == user.id
    assert created_event.subject_type == "message"
    assert created_event.subject_id == message.id
    assert created_event.data["message"]["body"] == "hello"

    assert deleted_event.sequence == 3
    assert deleted_event.type == "message.deleted"
    assert deleted_event.subject_id == message.id
    assert deleted_event.data["message"]["deletedAt"]
    assert Events.latest_sequence(workspace.id) == 3
    assert %{last_sequence: 3} = Repo.get!(DeliveryState, workspace.id)
  end

  test "numbering takes the given order, skips numbered events and needs the lease",
       %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, _message} = Messages.create_message(user, channel.id, %{body: "hello"})
    [first, second] = events(workspace.id)

    owner_id = Ecto.UUID.generate()
    {:ok, epoch, 0, 0} = Store.claim(workspace.id, owner_id, 15_000)

    assert {:ok, {[{second_id, 1}], 1}} = Store.number(workspace.id, owner_id, epoch, [second.id])
    assert second_id == second.id

    assert {:ok, {[{first_id, 2}], 2}} =
             Store.number(workspace.id, owner_id, epoch, [second.id, first.id])

    assert first_id == first.id
    assert {:ok, {[], 2}} = Store.number(workspace.id, owner_id, epoch, [first.id])

    :ok = Store.release(workspace.id, owner_id, epoch)

    {:ok, _new_epoch, 2, 0} =
      Store.claim(workspace.id, Ecto.UUID.generate(), 15_000)

    assert {:error, :lost_lease} = Store.number(workspace.id, owner_id, epoch, [])
  end

  test "sequences are independent per workspace", %{conn: conn} do
    %{user: first_user, workspace: first_workspace} =
      register_and_log_in_user(build_conn(), %{email: "event-first@example.local"})

    %{user: second_user, workspace: second_workspace} =
      register_and_log_in_user(conn, %{email: "event-second@example.local"})

    assert {:ok, _channel} = Messages.create_channel(first_user, first_workspace.id)
    assert {:ok, _channel} = Messages.create_channel(second_user, second_workspace.id)
    number_all!(first_workspace.id)
    number_all!(second_workspace.id)

    assert Events.latest_sequence(first_workspace.id) == 1
    assert Events.latest_sequence(second_workspace.id) == 1
  end

  test "rolled back events leave nothing behind", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)

    assert {:error, :discarded} =
             Events.transaction(fn ->
               Events.append!(workspace.id, "test.discarded",
                 actor_id: user.id,
                 data: %{"reason" => "test"}
               )

               Repo.rollback(:discarded)
             end)

    assert events(workspace.id) == []
    refute Repo.get(DeliveryState, workspace.id)
    refute workspace.id in Store.recoverable_workspace_ids(100)
  end

  test "rejects appends outside the state mutation transaction", %{conn: conn} do
    %{workspace: workspace} = register_and_log_in_user(conn)

    assert_raise ArgumentError, ~r/must be appended inside a database transaction/, fn ->
      Events.append!(workspace.id, "test.invalid")
    end
  end

  test "rejects event appends in an untracked repository transaction", %{conn: conn} do
    %{workspace: workspace} = register_and_log_in_user(conn)

    assert_raise ArgumentError, ~r/Backend.Events.transaction/, fn ->
      Repo.transaction(fn -> Events.append!(workspace.id, "test.invalid") end)
    end
  end

  test "recovery selects workspaces with unnumbered or undelivered events and no live lease",
       %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)
    assert {:ok, _channel} = Messages.create_channel(user, workspace.id)
    assert workspace.id in Store.recoverable_workspace_ids(100)

    owner_id = Ecto.UUID.generate()
    assert {:ok, epoch, 0, 0} = Store.claim(workspace.id, owner_id, 15_000)
    refute workspace.id in Store.recoverable_workspace_ids(100)

    assert {:ok, {[_numbered], 1}} =
             Store.number(workspace.id, owner_id, epoch, Enum.map(events(workspace.id), & &1.id))

    assert :ok = Store.release(workspace.id, owner_id, epoch)
    # Numbered, not delivered yet.
    assert workspace.id in Store.recoverable_workspace_ids(100)
  end

  test "returns events strictly after the supplied cursor", %{conn: conn} do
    %{user: user, workspace: workspace} = register_and_log_in_user(conn)

    {:ok, channel} = Messages.create_channel(user, workspace.id)
    {:ok, message} = Messages.create_message(user, channel.id, %{body: "hello"})
    {:ok, _thread} = Messages.create_thread(user, message.id)
    {:ok, _same_thread} = Messages.create_thread(user, message.id)
    number_all!(workspace.id)

    assert Enum.map(Events.list_after(workspace.id, 1), &{&1.sequence, &1.type}) == [
             {2, "message.created"},
             {3, "conversation.created"}
           ]

    assert [%{sequence: 2}] = Events.list_after(workspace.id, 1, limit: 1)
    assert Events.latest_sequence(workspace.id) == 3
  end

  defp events(workspace_id) do
    Repo.all(
      from event in Event,
        where: event.workspace_id == ^workspace_id,
        order_by: [asc: event.inserted_at, asc: event.id]
    )
  end

  # What a workspace's dispatcher does with events it hears of.
  defp number_all!(workspace_id) do
    owner_id = Ecto.UUID.generate()
    {:ok, epoch, _last, _checkpoint} = Store.claim(workspace_id, owner_id, 15_000)
    ids = Store.unnumbered_event_ids(workspace_id, 1_000)
    {:ok, _numbered} = Store.number(workspace_id, owner_id, epoch, ids)
    :ok = Store.release(workspace_id, owner_id, epoch)
  end
end
