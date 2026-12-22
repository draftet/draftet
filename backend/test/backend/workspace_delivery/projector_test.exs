defmodule Backend.WorkspaceDelivery.ProjectorTest do
  use BackendWeb.ConnCase

  alias Backend.{Events, Messages}
  alias Backend.WorkspaceDelivery.Projector

  test "sessions decide access from what was prepared once, without queries", %{conn: conn} do
    %{user: owner, workspace: workspace} = register_and_log_in_user(conn)

    %{user: member} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "member"})

    %{user: guest} =
      register_and_log_in_user(build_conn(), %{workspace: workspace, role: "guest"})

    {:ok, channel} = Messages.create_channel(owner, workspace.id)

    {:ok, {_message, event}} =
      Messages.create_message_with_event(owner, channel.id, %{body: "hi"})

    prepared = Projector.prepare(event)

    # A session's own answers, as it keeps them between events.
    user_cache = fn user ->
      {_, cache} =
        Backend.Authz.with_user_cache(prepared.authz, fn ->
          Projector.project(event, user, prepared)
        end)

      Map.merge(prepared.authz, cache)
    end

    caches = Map.new([owner, member, guest], &{&1.id, user_cache.(&1)})
    queries = count_queries()

    assert {:deliver, %{type: "message.created", data: %{event: delivered}}} =
             project(event, member, prepared, caches)

    # Encoded once for every session.
    assert Jason.decode!(Jason.encode!(delivered)) ==
             Jason.decode!(Jason.encode!(Events.serialize(event)))

    assert {:deliver, _} = project(event, owner, prepared, caches)
    assert :skip = project(event, guest, prepared, caches)
    assert queries.() == 0
  end

  defp project(event, user, prepared, caches) do
    {projection, _cache} =
      Backend.Authz.with_user_cache(caches[user.id], fn ->
        Projector.project(event, user, prepared)
      end)

    projection
  end

  defp count_queries do
    counter = :counters.new(1, [])
    handler = "projector-test-#{System.unique_integer([:positive])}"
    test = self()

    # The test's own queries: delivery processes of other tests may run meanwhile.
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
