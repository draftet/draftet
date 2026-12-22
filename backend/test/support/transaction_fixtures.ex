defmodule Backend.TransactionFixtures do
  @moduledoc "Submitting block operations in tests, the way clients do."

  alias Backend.{Blocks, Operations, TextCrdt}

  def submit!(workspace, user, operations) do
    Operations.submit!(
      %{
        "workspaceId" => workspace.id,
        "requestId" => Ecto.UUID.generate(),
        "deviceId" => "test-device",
        "transactions" => [
          %{
            "clientTransactionId" => Ecto.UUID.generate(),
            "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
            "operations" => operations
          }
        ]
      },
      user
    )
  end

  @doc "Creates a text block at the end of `parent_id` and returns its id."
  def create_block!(workspace, user, parent_id, text, type \\ "text") do
    id = Ecto.UUID.generate()
    submit!(workspace, user, [set_block(id, parent_id, text, type), list_after(parent_id, id)])
    id
  end

  def pointer(id), do: %{"table" => "block", "id" => id}

  def set_block(id, parent_id, text, type \\ "text") do
    %{
      "command" => "set",
      "pointer" => pointer(id),
      "args" => %{
        "id" => id,
        "type" => type,
        "parent_id" => parent_id,
        "textState" => Base.encode64(TextCrdt.put_plain_text(text).text_state)
      }
    }
  end

  def update_block(id, args),
    do: %{"command" => "update", "pointer" => pointer(id), "args" => args}

  def list_after(parent_id, id) do
    %{
      "command" => "listAfter",
      "pointer" => pointer(parent_id),
      "path" => ["children"],
      "args" => %{"id" => id}
    }
  end

  def list_remove(parent_id, id) do
    %{
      "command" => "listRemove",
      "pointer" => pointer(parent_id),
      "path" => ["children"],
      "args" => %{"id" => id}
    }
  end

  @doc "Deleting a block as the editor does: not alive, out of its parent."
  def delete_block(parent_id, id),
    do: [update_block(id, %{"alive" => false}), list_remove(parent_id, id)]

  @doc "Replaces a block's text; a whole state is a valid update, the server takes what's new."
  def text_update(id, text) do
    %{text_state: state} = id |> Blocks.stored_text() |> TextCrdt.put_plain_text(text)

    %{
      "command" => "textUpdate",
      "pointer" => pointer(id),
      "args" => %{"update" => Base.encode64(state)}
    }
  end

  @doc "Sets a block's text as spans, formatting included."
  def spans_update(id, spans) do
    state = with %{text_state: state} <- Blocks.stored_text(id), do: state
    {:ok, update} = TextCrdt.spans_update(state, spans)

    %{
      "command" => "textUpdate",
      "pointer" => pointer(id),
      "args" => %{"update" => Base.encode64(update)}
    }
  end
end
