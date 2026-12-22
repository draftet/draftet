defmodule Backend.Realtime do
  alias Backend.Accounts
  alias Backend.Blocks
  alias Backend.Functions.Cache
  alias Backend.Operations.Transaction
  alias BackendWeb.SessionSocket
  alias BackendWeb.Endpoint

  @max_text_update_bytes 64 * 1024

  def disconnect_workspace_user_sessions(workspace_user_id) do
    workspace_user_id
    |> Accounts.list_workspace_session_token_hashes()
    |> disconnect_session_token_hashes()
  end

  def disconnect_session_token_hashes(token_hashes) do
    Enum.each(token_hashes, fn token_hash ->
      Endpoint.broadcast(SessionSocket.id_from_token_hash(token_hash), "disconnect", %{})
    end)
  end

  def broadcast_transactions(transactions) when is_list(transactions) do
    Enum.each(transactions, &broadcast_transaction/1)

    transactions
    |> Enum.map(& &1.workspace_id)
    |> Enum.uniq()
    |> Enum.each(&Backend.LiveQueries.changed/1)
  end

  @doc """
  The `textUpdate`s among `operations` as `%{blockId, update}` for live delivery, or `nil` when
  together they are too large to push; clients sync the page instead.
  """
  def text_updates(operations) do
    updates =
      for %{command: "textUpdate", pointer: %{"id" => block_id}, args: %{"update" => update}} <-
            operations,
          do: %{blockId: block_id, update: update}

    if updates |> Enum.map(&byte_size(&1.update)) |> Enum.sum() <= @max_text_update_bytes,
      do: updates
  end

  @doc "Tells clients on a branch's original and copy that the original's branches changed."
  def broadcast_branches_changed(%{page_id: page_id, branch_page_id: branch_page_id}) do
    for id <- [page_id, branch_page_id] do
      Endpoint.broadcast("page:#{id}", "branches_changed", %{pageId: id})
    end

    :ok
  end

  defp broadcast_transaction(%Transaction{} = transaction) do
    block_ids = changed_block_ids(transaction.operations)
    table_row_ids = changed_table_row_ids(transaction.operations)
    # Rows the operations name with their table: each its own page, in that table.
    rows = named_rows(transaction.operations)
    other_block_ids = Enum.reject(block_ids, &Map.has_key?(rows, &1))

    table_ids =
      (changed_table_ids(transaction.workspace_id, transaction.operations) ++
         transaction.affected_table_ids ++
         Map.values(rows) ++
         (transaction.workspace_id
          |> Blocks.containing_table_rows(other_block_ids)
          |> Enum.map(&elem(&1, 0))))
      |> Enum.uniq()

    if block_ids != [] do
      payload = %{
        type: "blocks_changed",
        workspaceId: transaction.workspace_id,
        blockIds: block_ids,
        changedAt: transaction.inserted_at,
        actorId: transaction.actor_id,
        clientTransactionId: transaction.client_transaction_id,
        textOnly: Enum.all?(transaction.operations, &(&1.command == "textUpdate")),
        textUpdates: text_updates(transaction.operations)
      }

      (Enum.filter(block_ids, &Map.has_key?(rows, &1)) ++
         Blocks.containing_page_ids(transaction.workspace_id, other_block_ids))
      |> Enum.uniq()
      |> Enum.each(fn page_id ->
        Endpoint.broadcast(
          "page:#{page_id}",
          "blocks_changed",
          Map.put(payload, :pageId, page_id)
        )
      end)
    end

    Enum.each(table_ids, fn table_id ->
      Backend.Tables.Changes.notify_changed(table_id)

      row_ids =
        table_row_ids
        |> Enum.filter(fn {changed_table_id, _row_id} -> changed_table_id == table_id end)
        |> Enum.map(&elem(&1, 1))
        |> Enum.uniq()

      payload = %{
        type: "table_changed",
        workspaceId: transaction.workspace_id,
        tableId: table_id,
        changedAt: transaction.inserted_at,
        actorId: transaction.actor_id,
        clientTransactionId: transaction.client_transaction_id,
        rowIds: row_ids
      }

      # A table moves only with a change the workspace's version counts.
      Cache.kept({:containing_pages, transaction.workspace_id, table_id}, fn ->
        Blocks.containing_page_ids(transaction.workspace_id, [table_id])
      end)
      |> Enum.each(fn page_id ->
        Endpoint.broadcast(
          "page:#{page_id}",
          "table_changed",
          Map.put(payload, :pageId, page_id)
        )
      end)

      row_ids
      |> Enum.each(fn row_id ->
        Endpoint.broadcast(
          "page:#{row_id}",
          "table_changed",
          Map.put(payload, :pageId, row_id)
        )
      end)
    end)
  end

  defp changed_table_row_ids(operations) do
    operations
    |> Enum.flat_map(fn operation ->
      args = operation.args || %{}
      pointer_id = Map.get(operation.pointer || %{}, "id") || Map.get(operation.pointer || %{}, :id)

      cond do
        operation.command in ["setTableCell", "addTableRelation", "removeTableRelation"] ->
          table_id = Map.get(args, "tableId") || Map.get(args, :tableId)
          row_id = Map.get(args, "rowId") || Map.get(args, :rowId)
          if is_binary(table_id) and is_binary(row_id), do: [{table_id, row_id}], else: []

        operation.command in ["deleteTableRow", "restoreTableRow"] ->
          table_id = Map.get(args, "tableId") || Map.get(args, :tableId)
          if is_binary(table_id) and is_binary(pointer_id), do: [{table_id, pointer_id}], else: []

        operation.command == "moveTableRow" ->
          source_id = Map.get(args, "sourceTableId") || Map.get(args, :sourceTableId)
          target_id = Map.get(args, "targetTableId") || Map.get(args, :targetTableId)

          if is_binary(pointer_id) do
            [source_id, target_id]
            |> Enum.filter(&is_binary/1)
            |> Enum.map(&{&1, pointer_id})
          else
            []
          end

        true ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp changed_block_ids(operations) do
    operations
    |> Enum.flat_map(&operation_block_ids/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp operation_block_ids(operation) do
    if operation.command in [
         "pageOpened",
         "sidebarAddPrivatePage",
         "sidebarAddFavorite",
         "sidebarSetLayout",
         "sidebarMoveItem",
         "sidebarRemoveItem"
       ] do
      []
    else
      block_operation_ids(operation)
    end
  end

  defp block_operation_ids(operation) do
    pointer_id =
      case operation.pointer do
        %{"table" => "block", "id" => id} -> [id]
        %{table: "block", id: id} -> [id]
        _ -> []
      end

    pointer_id ++ args_block_ids(operation.command, operation.args || %{})
  end

  defp args_block_ids("set", args),
    do: only_binary_ids([Map.get(args, "id") || Map.get(args, :id)])

  defp args_block_ids(command, args)
       when command in ["listAfter", "listBefore", "listRemove"],
       do: only_binary_ids([Map.get(args, "id") || Map.get(args, :id)])

  defp args_block_ids("insertChildrenAfter", args),
    do: only_binary_ids(Map.get(args, "ids") || Map.get(args, :ids) || [])

  defp args_block_ids(_command, _args), do: []

  defp only_binary_ids(ids), do: Enum.filter(ids, &is_binary/1)

  # The tables an operation names, and those whose values depend on the fields it writes
  # (`Backend.Tables.relation_affected_table_ids/2`), looked up for all of them at once.
  defp changed_table_ids(workspace_id, operations) do
    named =
      Enum.map(operations, fn operation ->
        if operation.command in [
             "createTableField",
             "updateTableField",
             "createTableRow",
             "deleteTableRow",
             "restoreTableRow",
             "duplicateTableRow",
             "reorderTableRow",
             "moveTableRow",
             "permanentlyDeleteTableRow",
             "reorderTableField",
             "reorderTableViewField",
             "setTableViewFieldVisibility",
             "deleteTableField",
             "restoreTableField",
             "permanentlyDeleteTableField",
             "convertTableField",
             "createTableFieldOption",
             "updateTableFieldOption",
             "reorderTableFieldOption",
             "deleteTableFieldOption",
             "restoreTableFieldOption",
             "setTableCell",
             "addTableRelation",
             "removeTableRelation"
           ] do
          args = operation.args || %{}

          explicit_ids =
            only_binary_ids([
              Map.get(args, "tableId") || Map.get(args, :tableId),
              Map.get(args, "sourceTableId") || Map.get(args, :sourceTableId),
              Map.get(args, "targetTableId") || Map.get(args, :targetTableId)
            ])

          if operation.command in [
               "setTableCell",
               "addTableRelation",
               "removeTableRelation",
               "updateTableField"
             ] do
            field_id =
              Map.get(args, "fieldId") || Map.get(args, :fieldId) ||
                Map.get(operation.pointer || %{}, "id") || Map.get(operation.pointer || %{}, :id)

            table_id = Map.get(args, "tableId") || Map.get(args, :tableId)
            {explicit_ids, [{table_id, field_id}]}
          else
            {explicit_ids, []}
          end
        else
          {[], []}
        end
      end)

    fields = Enum.flat_map(named, &elem(&1, 1))

    affected =
      if fields == [],
        do: [],
        else:
          Cache.kept({:relation_affected, workspace_id, Enum.sort(fields)}, fn ->
            Backend.Tables.relation_affected_table_ids(workspace_id, fields)
          end)

    (Enum.flat_map(named, &elem(&1, 0)) ++ affected)
    |> Enum.uniq()
  end

  @row_lifecycle_commands ~w(createTableRow deleteTableRow restoreTableRow duplicateTableRow
                             reorderTableRow moveTableRow)

  # Row id => table id, for rows the operations create, delete or write cells of.
  defp named_rows(operations) do
    for operation <- operations,
        {row_id, table_id} <- [named_row(operation)],
        is_binary(row_id) and is_binary(table_id),
        into: %{},
        do: {row_id, table_id}
  end

  defp named_row(%{command: "setTableCell", args: args}) when is_map(args),
    do: {args["rowId"], args["tableId"]}

  defp named_row(%{command: "moveTableRow", pointer: %{"id" => id}, args: args})
       when is_map(args),
       do: {id, args["targetTableId"] || args["sourceTableId"]}

  defp named_row(%{command: command, pointer: %{"id" => id}, args: args})
       when command in @row_lifecycle_commands and is_map(args),
       do: {id, args["tableId"]}

  defp named_row(_operation), do: {nil, nil}
end
