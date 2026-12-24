defmodule Backend.Agents.Triggers do
  @moduledoc """
  Automated triggers that wake an agent into a new `team` session when a workspace event occurs
  (e.g. a new row is created in a Bugs table, or a Status field changes to "Needs Triage").

  Triggered sessions have no human prompter (`started_by == agent.id`), so they execute strictly
  within the agent's own shared/group permissions — never escalating to any human's access.
  Self-triggered updates (`actor_id == agent.id`) are ignored to prevent feedback loops.
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Agents
  alias Backend.Agents.{Activity, Agent, Delivery, Session, Trigger}
  alias Backend.Blocks.Block
  alias Backend.Tables.{Field, FieldOption, Row}
  alias Backend.{Authz, Events, Repo}

  @max_trigger_depth 3
  @max_fires_per_minute 20
  @row_cooldown_seconds 5

  def max_trigger_depth, do: @max_trigger_depth
  def max_fires_per_minute, do: @max_fires_per_minute

  def has_update_triggers?(workspace_id, table_ids) when is_list(table_ids) do
    table_ids != [] and
      Repo.exists?(
        from t in Trigger,
          where:
            t.workspace_id == ^workspace_id and t.table_id in ^table_ids and
              t.kind == "table_row_updated" and t.enabled == true
      )
  end

  @doc "Those of the tables with an enabled trigger for new rows."
  def tables_with_row_created_triggers(_workspace_id, []), do: MapSet.new()

  def tables_with_row_created_triggers(workspace_id, table_ids) do
    Repo.all(
      from t in Trigger,
        where:
          t.workspace_id == ^workspace_id and t.table_id in ^table_ids and
            t.kind == "table_row_created" and t.enabled == true,
        distinct: true,
        select: t.table_id
    )
    |> MapSet.new()
  end

  def list_triggers(user, agent_id) do
    with {:ok, agent} <- Agents.agent_for(user, agent_id, :view) do
      triggers =
        Repo.all(
          from t in Trigger,
            where: t.agent_id == ^agent.id and t.workspace_id == ^user.workspace_id,
            order_by: [desc: t.inserted_at],
            preload: [:table, :field]
        )

      {:ok, Enum.map(triggers, &serialize_trigger/1)}
    end
  end

  def create_trigger(user, agent_id, attrs) do
    with {:ok, agent} <- Agents.agent_for(user, agent_id, :edit_content),
         :ok <-
           if(Agent.personal?(agent),
             do: {:error, :triggers_require_shared_agent},
             else: :ok
           ),
         {:ok, table} <- viewable_table(user, attrs["tableId"]),
         {:ok, field_id} <- optional_table_field(user.workspace_id, table.id, attrs["fieldId"]) do
      %Trigger{
        workspace_id: user.workspace_id,
        agent_id: agent.id,
        created_by: user.id
      }
      |> Trigger.changeset(%{
        kind: attrs["kind"] || "table_row_created",
        table_id: table.id,
        field_id: field_id,
        match_value: normalize_blank(attrs["matchValue"]),
        prompt_template: to_string(attrs["promptTemplate"] || ""),
        enabled: Map.get(attrs, "enabled", true) != false,
        ignore_agents: Map.get(attrs, "ignoreAgents", true) != false
      })
      |> Repo.insert()
      |> case do
        {:ok, trigger} -> {:ok, trigger |> Repo.preload([:table, :field]) |> serialize_trigger()}
        error -> error
      end
    end
  end

  def update_trigger(user, agent_id, trigger_id, attrs) do
    with {:ok, agent} <- Agents.agent_for(user, agent_id, :edit_content),
         {:ok, uuid} <- cast_uuid(trigger_id),
         %Trigger{} = trigger <-
           Repo.get_by(Trigger,
             id: uuid,
             agent_id: agent.id,
             workspace_id: user.workspace_id
           ),
         {:ok, field_id} <-
           (if Map.has_key?(attrs, "fieldId") do
              optional_table_field(user.workspace_id, trigger.table_id, attrs["fieldId"])
            else
              {:ok, trigger.field_id}
            end) do
      changes =
        %{}
        |> then(&if(Map.has_key?(attrs, "enabled"), do: Map.put(&1, :enabled, attrs["enabled"] == true), else: &1))
        |> then(&if(Map.has_key?(attrs, "ignoreAgents"), do: Map.put(&1, :ignore_agents, attrs["ignoreAgents"] == true), else: &1))
        |> then(&if(Map.has_key?(attrs, "promptTemplate"), do: Map.put(&1, :prompt_template, to_string(attrs["promptTemplate"] || "")), else: &1))
        |> then(&if(Map.has_key?(attrs, "matchValue"), do: Map.put(&1, :match_value, normalize_blank(attrs["matchValue"])), else: &1))
        |> then(&if(Map.has_key?(attrs, "fieldId"), do: Map.put(&1, :field_id, field_id), else: &1))

      trigger
      |> Trigger.changeset(changes)
      |> Repo.update()
      |> case do
        {:ok, updated} -> {:ok, updated |> Repo.preload([:table, :field]) |> serialize_trigger()}
        error -> error
      end
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  def delete_trigger(user, agent_id, trigger_id) do
    with {:ok, agent} <- Agents.agent_for(user, agent_id, :edit_content),
         {:ok, uuid} <- cast_uuid(trigger_id),
         %Trigger{} = trigger <-
           Repo.get_by(Trigger,
             id: uuid,
             agent_id: agent.id,
             workspace_id: user.workspace_id
           ) do
      Repo.delete!(trigger)
      :ok
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  def serialize_trigger(%Trigger{} = t) do
    %{
      id: t.id,
      agentId: t.agent_id,
      kind: t.kind,
      tableId: t.table_id,
      tableName: (t.table && t.table.text) || "",
      fieldId: t.field_id,
      fieldName: (t.field && t.field.name) || nil,
      matchValue: t.match_value,
      promptTemplate: t.prompt_template,
      enabled: t.enabled,
      ignoreAgents: t.ignore_agents,
      insertedAt: t.inserted_at
    }
  end

  @doc """
  Fires any enabled `table_row_created` triggers on `table_id`. Safe to call after row creation;
  no-ops quickly when no triggers exist.
  """
  def fire_table_row_created(
        workspace_id,
        actor_id,
        table_id,
        row_id,
        row_title \\ nil,
        opts \\ []
      ) do
    triggers =
      Repo.all(
        from t in Trigger,
          where:
            t.workspace_id == ^workspace_id and t.table_id == ^table_id and
              t.kind == "table_row_created" and t.enabled == true,
          preload: [:table, agent: [:user, :block]]
      )

    if triggers != [] do
      row_title = row_title || load_row_title(row_id)

      for trigger <- triggers do
        maybe_fire_trigger(trigger, actor_id, row_id, row_title, nil, nil, opts)
      end
    end

    :ok
  end

  @doc """
  Fires any enabled `table_row_updated` triggers on `table_id` matching `field_id` / `raw_value`.
  """
  def fire_table_row_updated(
        workspace_id,
        actor_id,
        table_id,
        row_id,
        field_id,
        raw_value,
        opts \\ []
      ) do
    triggers =
      Repo.all(
        from t in Trigger,
          where:
            t.workspace_id == ^workspace_id and t.table_id == ^table_id and
              t.kind == "table_row_updated" and t.enabled == true and
              (is_nil(t.field_id) or t.field_id == ^field_id),
          preload: [:table, :field, agent: [:user, :block]]
      )

    if triggers != [] do
      display_val = display_field_value(field_id, raw_value)
      row_title = load_row_title(row_id)

      for trigger <- triggers, value_matches?(trigger.match_value, display_val) do
        maybe_fire_trigger(trigger, actor_id, row_id, row_title, trigger.field, display_val, opts)
      end
    end

    :ok
  end

  defp maybe_fire_trigger(
         %Trigger{agent: %Agent{user: %WorkspaceUser{status: "active"}, block: %Block{alive: true}} = agent, table: %Block{alive: true} = table} = trigger,
         actor_id,
         row_id,
         row_title,
         field,
         display_val,
         opts
       ) do
    source_depth = Keyword.get(opts, :trigger_depth, 0)
    next_depth = source_depth + 1

    cond do
      # Never trigger personal agents automatically; triggers are strictly for shared team agents.
      Agent.personal?(agent) ->
        :skip

      # Never trigger an agent from its own edits (prevents infinite loops).
      actor_id == agent.id ->
        :skip

      # Hard cap on chained trigger hops even when agent-to-agent triggering is enabled.
      next_depth > @max_trigger_depth ->
        :skip

      # By default, ignore edits made by any agent to prevent A -> B -> A feedback loops.
      trigger.ignore_agents and actor_is_agent?(actor_id, opts) ->
        :skip

      # Autonomous trigger runs strictly with the agent's own access (no human prompter).
      not Authz.with_fresh_cache(fn -> Authz.can?(agent.user, :view, table) end) ->
        :skip

      # Dedupe rapid/overlapping fires of the same trigger on the same row.
      recently_fired_or_active_for_row?(trigger.id, row_id) ->
        :skip

      # Per-trigger rate limit safety net.
      rate_limited?(trigger.id) ->
        :skip

      true ->
        prompt = render_prompt(trigger, table, row_id, row_title, field, display_val)
        title = trigger_session_title(trigger, table, row_title)
        start_triggered_session!(trigger, agent, table, row_id, title, prompt, next_depth)
    end
  end

  defp maybe_fire_trigger(_trigger, _actor_id, _row_id, _row_title, _field, _display_val, _opts),
    do: :skip

  defp actor_is_agent?(actor_id, opts) do
    case Keyword.fetch(opts, :actor_account_type) do
      {:ok, type} when is_binary(type) ->
        type == "agent"

      _ ->
        Repo.exists?(
          from u in WorkspaceUser,
            where: u.id == ^actor_id and u.account_type == "agent"
        )
    end
  end

  defp recently_fired_or_active_for_row?(trigger_id, row_id) do
    cutoff = DateTime.add(DateTime.utc_now(), -@row_cooldown_seconds, :second)

    Repo.exists?(
      from s in Session,
        where:
          s.trigger_id == ^trigger_id and s.trigger_row_id == ^row_id and
            ((s.state in ["pending", "running", "waiting"] and is_nil(s.finished_at)) or
               s.inserted_at >= ^cutoff)
    )
  end

  defp rate_limited?(trigger_id) do
    cutoff = DateTime.add(DateTime.utc_now(), -60, :second)

    Repo.aggregate(
      from(s in Session,
        where: s.trigger_id == ^trigger_id and s.inserted_at >= ^cutoff
      ),
      :count
    ) >= @max_fires_per_minute
  end

  defp start_triggered_session!(trigger, agent, table, row_id, title, prompt, trigger_depth) do
    Delivery.transaction(fn ->
      session =
        Repo.insert!(%Session{
          workspace_id: agent.workspace_id,
          agent_id: agent.id,
          started_by: agent.id,
          page_id: nil,
          title: String.slice(title, 0, 120),
          state: "pending",
          visibility: "team",
          trigger_depth: trigger_depth,
          trigger_id: trigger.id,
          trigger_row_id: row_id
        })

      message =
        Repo.insert!(%Activity{
          id: Ecto.UUID.generate(),
          session_id: session.id,
          position: 1,
          turn: 0,
          kind: "user_message",
          status: "pending",
          data: %{
            "text" => prompt,
            "author" => %{"id" => agent.id, "name" => "Trigger (#{table.text || "Table"})"}
          }
        })

      Events.append!(session.workspace_id, "agent_session.updated",
        actor_id: agent.id,
        subject_type: "agent_session",
        subject_id: session.id,
        data: %{"sessionId" => session.id, "agentId" => agent.id}
      )

      instructions =
        case String.trim(agent.instructions || "") do
          "" -> ""
          text -> "\n\nAgent instructions:\n#{text}"
        end

      full_text = """
      You are #{agent.user.name}, an agent in Draftet. An automated trigger started this session. Use the `draftet` MCP tools (`get_table`, `query_table`, `update_table_row`, `read_page`, etc.) to inspect and act on it.#{instructions}

      #{prompt}
      """

      Delivery.append!(agent.id, "session.created", session.id, %{
        "session" => Agents.serialize_agent_session(session),
        "message" => Agents.serialize_activity(message),
        "text" => full_text
      })

      session
    end)
  end

  defp render_prompt(trigger, table, row_id, row_title, field, display_val) do
    table_name = table.text || "Untitled table"
    title = row_title || "Untitled row"
    template = String.trim(trigger.prompt_template || "")

    base =
      if template == "" do
        case trigger.kind do
          "table_row_created" ->
            "A new row was added to \"#{table_name}\": \"#{title}\" (row id: #{row_id}, table id: #{table.id})."

          "table_row_updated" ->
            field_desc = if field, do: " field \"#{field.name}\"", else: ""
            val_desc = if display_val, do: " to \"#{display_val}\"", else: ""
            "Row \"#{title}\" in \"#{table_name}\" updated#{field_desc}#{val_desc} (row id: #{row_id}, table id: #{table.id})."
        end
      else
        field_name = (field && field.name) || ""

        template
        |> String.replace("{{row.id}}", to_string(row_id))
        |> String.replace("{{row_id}}", to_string(row_id))
        |> String.replace("{{row.title}}", title)
        |> String.replace("{{row_title}}", title)
        |> String.replace("{{table.id}}", table.id)
        |> String.replace("{{table_id}}", table.id)
        |> String.replace("{{table.name}}", table_name)
        |> String.replace("{{table}}", table_name)
        |> String.replace("{{field.name}}", field_name)
        |> String.replace("{{field}}", field_name)
        |> String.replace("{{value}}", to_string(display_val || ""))
      end

    base
  end

  defp trigger_session_title(trigger, table, row_title) do
    table_name = table.text || "Table"
    title = if is_binary(row_title) and String.trim(row_title) != "", do: row_title, else: "New row"

    case trigger.kind do
      "table_row_created" -> "#{table_name}: #{title}"
      "table_row_updated" -> "Updated #{table_name}: #{title}"
    end
  end

  defp load_row_title(row_id) do
    case Repo.get(Row, row_id) do
      %Row{title: title} when is_binary(title) and title != "" -> title
      _ -> nil
    end
  end

  defp display_field_value(_field_id, nil), do: nil

  defp display_field_value(field_id, raw_value) do
    case Repo.get(Field, field_id) do
      %Field{type: type} when type in [:select, :status] and is_binary(raw_value) ->
        case Repo.get_by(FieldOption, id: raw_value, field_id: field_id) do
          %FieldOption{name: name} -> name
          nil -> raw_value
        end

      _ ->
        to_string(raw_value)
    end
  end

  defp value_matches?(nil, _display_val), do: true
  defp value_matches?("", _display_val), do: true
  defp value_matches?(_expected, nil), do: false

  defp value_matches?(expected, actual) do
    String.downcase(String.trim(expected)) == String.downcase(String.trim(to_string(actual)))
  end

  defp viewable_table(user, table_id) do
    with {:ok, uuid} <- cast_uuid(table_id),
         %Block{type: :table, alive: true} = table <-
           Repo.get_by(Block, id: uuid, workspace_id: user.workspace_id),
         true <- Authz.can?(user, :view, table) do
      {:ok, table}
    else
      _ -> {:error, :not_found}
    end
  end

  defp optional_table_field(_workspace_id, _table_id, nil), do: {:ok, nil}
  defp optional_table_field(_workspace_id, _table_id, ""), do: {:ok, nil}

  defp optional_table_field(workspace_id, table_id, field_id) do
    with {:ok, uuid} <- cast_uuid(field_id),
         %Field{alive: true} <-
           Repo.get_by(Field, id: uuid, workspace_id: workspace_id, table_id: table_id) do
      {:ok, uuid}
    else
      _ -> {:error, :invalid_field}
    end
  end

  defp cast_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_uuid(_), do: {:error, :not_found}

  defp normalize_blank(nil), do: nil

  defp normalize_blank(val) do
    case val |> to_string() |> String.trim() do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
