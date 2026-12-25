defmodule BackendWeb.EditingRequests do
  @moduledoc """
  The requests a client makes while editing, sent over the workspace channel
  (`BackendWeb.WorkspaceChannel`) and answered there:

  - `transactions:submit`: applies the client's transactions (`Backend.Operations.submit!/2`).
  - `page:load`: a page's content, or what changed `since` a version (`Backend.PageSync.load/3`).
  - `pages:catch_up`: the pages changed since a cursor (`Backend.PageSync.catch_up/4`).
  - `page:table_properties`: the row properties of a page that is a table row.
  - `page:offline_merge`: merges a device's offline edits into a page (`Backend.Branches.merge_offline/6`).

  Each answers `{:ok, body}` or `{:error, status, body}`, `status` an HTTP status code so clients
  tell errors apart as they did over HTTP. The user is looked up from the session token on every
  request, so a revoked or expired session stops working at once.
  """

  require Logger

  alias Backend.{
    Accounts,
    Authz,
    Blocks,
    Branches,
    Monitoring,
    Operations,
    PageSync,
    Repo,
    Tables,
    Workspaces
  }

  alias BackendWeb.BranchController

  @events ~w(transactions:submit page:load pages:catch_up page:table_properties page:offline_merge)
  @block_types ~w(page table conversation agent table_view database_view image text heading_1 heading_2 heading_3 heading_4 bullet_list numbered_list todo quote code divider callout html embed app app_embed)

  def events, do: @events

  def run(event, payload, token) when event in @events do
    case token && Accounts.get_workspace_user_by_session_token(token) do
      nil -> error(401, "authentication required")
      user -> handle(event, payload, user)
    end
  end

  defp handle("transactions:submit", payload, user) do
    payload = Operations.normalize_payload(payload)
    workspace = payload |> Map.fetch!("workspaceId") |> Workspaces.get_workspace!()

    case Operations.submit(payload, user, authorize: [user], workspace: workspace) do
      {:ok, transactions} ->
        operations = Enum.flat_map(payload["transactions"], & &1["operations"])
        conflicts = Tables.CellConflicts.conflicted(user.id, operations)

        {:ok,
         %{
           status: "ok",
           transactions: Enum.map(transactions, &serialize_transaction/1),
           cellConflicts: conflicts != [],
           conflictCells: conflicts
         }}

      {:error, {:forbidden, requirement}} ->
        {:error, 403,
         %{
           status: "error",
           code: "forbidden",
           error: "operation forbidden",
           requirements: [requirement]
         }}
    end
  rescue
    error in Backend.Usage.QuotaExceededError ->
      {:error, 413,
       %{
         status: "error",
         code: error.code || "quota_exceeded",
         error: Exception.message(error),
         usedBytes: error.used_bytes,
         limitBytes: error.limit_bytes
       }}

    error in Backend.Usage.WorkspaceStateError ->
      status = if error.state == "suspended", do: 403, else: 423

      {:error, status,
       %{
         status: "error",
         code: "workspace_#{error.state}",
         error: Exception.message(error)
       }}

    error in Backend.TextCrdt.UpdateError ->
      {:error, 409,
       %{
         status: "error",
         code: "text_update_rejected",
         error: Exception.message(error),
         blockId: error.block_id,
         reason: error.reason
       }}

    # People read it beside the change they made (the list of unsaved changes).
    _ in Ecto.NoResultsError ->
      error(400, "What this changes was deleted, or isn't there")

    error in [
      ArgumentError,
      KeyError,
      Ecto.ConstraintError,
      Ecto.Query.CastError,
      Ecto.InvalidChangesetError
    ] ->
      log_refused(error, __STACKTRACE__, payload)
      error(400, Exception.message(error))
  end

  defp handle("pages:catch_up", payload, user), do: catch_up(payload, user)

  defp handle("page:load", payload, user),
    do: load_page(payload["pageId"], payload["since"], user)

  defp handle("page:table_properties", payload, user) do
    with {:ok, page} <- page(payload["pageId"], user, :view) do
      row_properties = Tables.serialize_row_properties(page.workspace_id, page.id, user)
      table = if row_properties, do: Blocks.get_block!(row_properties.tableId), else: nil

      {:ok,
       %{
         rowProperties: row_properties,
         access:
           Authz.access_snapshot(user, Workspaces.get_workspace!(page.workspace_id),
             resources: Enum.reject([page, table], &is_nil/1)
           )
       }}
    end
  end

  # `base` and `result` map block ids to `{type, alive, parentId, children, properties,
  # textSpans}`. Answers `status: "merged"`, `status: "branched"` with the offline branch that
  # holds the edits, or `status: "recovered"` when the row/page was deleted or had pages disabled
  # while offline and the edits were preserved in a standalone private recovery page.
  defp handle("page:offline_merge", payload, user) do
    with {:ok, page_id} <- uuid(payload["pageId"]),
         {:ok, client_merge_id} <- uuid(payload["clientMergeId"]),
         {:ok, base} <- offline_blocks(payload["base"]),
         {:ok, result} <- offline_blocks(payload["result"]) do
      name =
        payload |> Map.get("name", "") |> to_string() |> String.trim() |> String.slice(0, 200)

      name = if name == "", do: "Offline changes", else: name

      case Blocks.get_block(page_id) do
        %Backend.Blocks.Block{alive: true} = page ->
          with :ok <- authorize_page(page, user, :edit_content),
               :ok <- not_a_branch(page) do
            case Branches.merge_offline(user, page, base, result, client_merge_id, name) do
              {:ok, :merged} ->
                {:ok, %{status: "merged"}}

              {:ok, branch} ->
                branch = Repo.preload(branch, [:creator, :page])
                {:ok, %{status: "branched", branch: BranchController.serialize_branch(branch)}}

              {:error, :page_gone} ->
                recover_missing_offline_page(user, page_id, result, client_merge_id, name)

              {:error, :outside_page} ->
                error(422, "a block isn't on this page")

              {:error, :busy} ->
                {:error, 409,
                 %{status: "error", code: "busy", error: "The page is busy, try again"}}
            end
          end

        _missing_or_dead ->
          recover_missing_offline_page(user, page_id, result, client_merge_id, name)
      end
    end
  end

  # The device may drop the edit for this answer. Mostly the edit is at fault (a row deleted
  # meanwhile), but a mistake of ours raises the same: some errors hardly come from anything else.
  defp log_refused(error, stacktrace, payload) do
    commands =
      for %{"operations" => [_ | _] = operations} <- List.wrap(payload["transactions"]),
          %{"command" => command} when is_binary(command) <- operations,
          uniq: true,
          do: String.slice(command, 0, 40)

    level =
      if error.__struct__ in [KeyError, Ecto.ConstraintError, Ecto.Query.CastError],
        do: :error,
        else: :warning

    Logger.log(
      level,
      "edit refused, #{inspect(Enum.take(commands, 10))}: " <>
        Monitoring.describe(error, stacktrace)
    )
  end

  defp authorize_page(page, user, capability) do
    if Authz.can?(user, capability, page),
      do: :ok,
      else: error(403, "workspace access denied")
  end

  defp recover_missing_offline_page(user, page_id, result, client_merge_id, name) do
    case missing_page_reason(user, page_id) do
      {:ok, reason} ->
        case Branches.recover_offline(user, page_id, result, client_merge_id, name) do
          {:ok, recovered} ->
            {:ok,
             %{
               status: "recovered",
               reason: reason,
               pageId: recovered.id,
               title: recovered.text
             }}

          {:error, :busy} ->
            {:error, 409, %{status: "error", code: "busy", error: "The page is busy, try again"}}

          {:error, _reason} ->
            {:error, 410,
             %{status: "error", code: reason, error: missing_page_error_message(reason)}}
        end

      :not_found ->
        error(404, "page not found")
    end
  end

  defp missing_page_reason(user, page_id) do
    case Repo.get_by(Backend.Tables.Row, workspace_id: user.workspace_id, id: page_id) do
      %Backend.Tables.Row{alive: false, table_id: table_id} ->
        if can_view_table?(user, table_id), do: {:ok, "row_deleted"}, else: :not_found

      %Backend.Tables.Row{alive: true, table_id: table_id} ->
        if can_view_table?(user, table_id), do: {:ok, "row_pages_disabled"}, else: :not_found

      nil ->
        case Blocks.get_block(page_id) do
          %Backend.Blocks.Block{workspace_id: workspace_id, alive: false} = block
          when workspace_id == user.workspace_id ->
            if Authz.can?(user, :edit_content, block), do: {:ok, "page_deleted"}, else: :not_found

          _ ->
            :not_found
        end
    end
  end

  defp can_view_table?(user, table_id) do
    case Blocks.get_block(table_id) do
      %Backend.Blocks.Block{} = table -> Authz.can?(user, :view, table)
      nil -> false
    end
  end

  defp missing_page_error_message("row_deleted"), do: "This row was deleted"

  defp missing_page_error_message("row_pages_disabled"),
    do: "This row was moved to a table with pages turned off"

  defp missing_page_error_message("page_deleted"), do: "This page was deleted"

  @doc "`pages:catch_up` (`Backend.PageSync.catch_up/4`), also served over HTTP."
  def catch_up(payload, user) do
    kept = payload |> Map.get("keptPageIds", []) |> List.wrap() |> Enum.filter(&is_binary/1)
    limit = if is_integer(payload["limit"]), do: [limit: payload["limit"]], else: []

    case PageSync.catch_up(user, payload["cursor"], MapSet.new(kept), limit) do
      {:ok, body} -> {:ok, body}
      {:error, :invalid_cursor} -> error(400, "invalid cursor")
    end
  end

  @doc "`page:load` (`Backend.PageSync.load/3`), also served over HTTP."
  def load_page(page_id, since, user) do
    case parse_since(since) do
      {:ok, since} -> load_page_since(page_id, since, user)
      :error -> error(400, "invalid since")
    end
  end

  defp load_page_since(page_id, since, user) do
    case PageSync.load(user, page_id, since) do
      {:ok, body} ->
        workspace = Workspaces.get_workspace!(user.workspace_id)

        {:ok,
         Map.merge(body, %{
           workspace: %{id: workspace.id, name: workspace.name, slug: workspace.slug},
           actor: %{id: user.id, name: user.name, email: user.email},
           syncedAt: DateTime.utc_now()
         })}

      {:error, :not_found} ->
        error(404, "page not found")
    end
  end

  defp parse_since(nil), do: {:ok, nil}
  defp parse_since(since) when is_integer(since) and since >= 0, do: {:ok, since}

  defp parse_since(since) when is_binary(since) do
    case Integer.parse(since) do
      {since, ""} when since >= 0 -> {:ok, since}
      _ -> :error
    end
  end

  defp parse_since(_since), do: :error

  defp page(id, user, capability) do
    with {:ok, id} <- uuid(id),
         %{} = page <- Blocks.get_block(id) do
      if Authz.can?(user, capability, page),
        do: {:ok, page},
        else: error(403, "workspace access denied")
    else
      _missing -> error(404, "page not found")
    end
  end

  defp not_a_branch(page) do
    if Branches.for_branch_page(page.id),
      do: error(422, "a branch page can't be branched"),
      else: :ok
  end

  defp uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> error(400, "invalid id")
    end
  end

  defp uuid(_id), do: error(400, "invalid id")

  defp error(status, message), do: {:error, status, %{status: "error", error: message}}

  defp serialize_transaction(transaction) do
    %{
      id: transaction.id,
      requestId: transaction.request_id,
      workspaceId: transaction.workspace_id,
      actorId: transaction.actor_id,
      deviceId: transaction.device_id,
      clientTransactionId: transaction.client_transaction_id,
      clientCreatedAt: transaction.client_created_at,
      clientCommitTimeMs: transaction.client_commit_time_ms,
      operations:
        transaction.operations
        |> Enum.sort_by(& &1.index)
        |> Enum.map(
          &%{
            index: &1.index,
            command: &1.command,
            pointer: &1.pointer,
            path: &1.path,
            args: &1.args
          }
        )
    }
  end

  defp offline_blocks(blocks) when is_map(blocks) do
    Enum.reduce_while(blocks, {:ok, %{}}, fn {id, block}, {:ok, acc} ->
      case {Ecto.UUID.cast(id), offline_block(block)} do
        {{:ok, id}, {:ok, content}} -> {:cont, {:ok, Map.put(acc, id, content)}}
        _invalid -> {:halt, error(400, "invalid blocks")}
      end
    end)
  end

  defp offline_blocks(_blocks), do: error(400, "invalid blocks")

  defp offline_block(%{
         "type" => type,
         "alive" => alive,
         "parentId" => parent_id,
         "children" => children,
         "properties" => properties,
         "textSpans" => spans
       })
       when type in @block_types and is_boolean(alive) and
              (is_nil(parent_id) or is_binary(parent_id)) and is_list(children) and
              is_map(properties) and is_list(spans) do
    if Enum.all?(children, &is_binary/1) and
         Enum.all?(spans, &match?(%{"insert" => insert} when is_binary(insert), &1)) do
      {:ok,
       %{
         "type" => type,
         "alive" => alive,
         "parent_id" => parent_id,
         "children" => children,
         "properties" => properties,
         "text_spans" => spans
       }}
    else
      :error
    end
  end

  defp offline_block(_block), do: :error
end
