defmodule Backend.Messages.Message do
  use Ecto.Schema
  import Ecto.Changeset

  @body_formats ~w(plain markdown)
  @max_attachments 4
  @max_html_bytes 200_000
  @max_props_bytes 65_536
  @entry_re ~r/^[a-zA-Z0-9_-]{1,64}$/

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "messages" do
    field :body, :string
    field :body_format, :string, default: "plain"
    field :attachments, {:array, :map}, default: []
    field :edited_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    field :thread_id, :binary_id, virtual: true
    field :thread_reply_count, :integer, virtual: true, default: 0
    field :thread_unread_count, :integer, virtual: true, default: 0
    field :thread_last_read_at, :utc_datetime_usec, virtual: true
    field :reactions, {:array, :map}, virtual: true, default: []

    belongs_to :conversation, Backend.Messages.Conversation
    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :author, Backend.Accounts.WorkspaceUser, foreign_key: :author_id
    has_many :mentions, Backend.Messages.MessageMention

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(message, attrs) do
    message
    |> cast(attrs, [:conversation_id, :workspace_id, :author_id, :body, :body_format, :attachments])
    |> validate_required([:conversation_id, :workspace_id, :author_id, :body, :body_format])
    |> validate_length(:body, min: 1, max: 20_000)
    |> validate_inclusion(:body_format, @body_formats)
    |> validate_and_normalize_attachments()
  end

  defp validate_and_normalize_attachments(changeset) do
    case get_field(changeset, :attachments) do
      nil ->
        put_change(changeset, :attachments, [])

      list when is_list(list) and length(list) > @max_attachments ->
        add_error(changeset, :attachments, "at most #{@max_attachments} attachments are allowed")

      list when is_list(list) ->
        case normalize_attachments(list) do
          {:ok, normalized} -> put_change(changeset, :attachments, normalized)
          {:error, message} -> add_error(changeset, :attachments, message)
        end

      _ ->
        add_error(changeset, :attachments, "must be a list")
    end
  end

  defp normalize_attachments(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case normalize_attachment(item) do
        {:ok, norm} -> {:cont, {:ok, [norm | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp normalize_attachment(%{"type" => "app_embed"} = item) do
    app_id = item["appId"]
    entry = item["entry"] || "main"
    props = Map.get(item, "props", %{})
    height = item["height"]

    with {:ok, _} <- cast_uuid(app_id, "app_embed attachment requires a valid appId"),
         true <- is_binary(entry) and Regex.match?(@entry_re, entry),
         true <- is_map(props) and encoded_size(props) <= @max_props_bytes,
         {:ok, clean_height} <- validate_height(height) do
      base = %{
        "type" => "app_embed",
        "appId" => app_id,
        "entry" => entry,
        "props" => props
      }

      {:ok, if(clean_height, do: Map.put(base, "height", clean_height), else: base)}
    else
      {:error, reason} -> {:error, reason}
      false -> {:error, "invalid app_embed attachment entry or props"}
    end
  end

  defp normalize_attachment(%{"type" => "html"} = item) do
    html = item["html"]
    title = item["title"]
    height = item["height"]

    with true <- is_binary(html) and byte_size(html) > 0 and byte_size(html) <= @max_html_bytes,
         true <- is_nil(title) or (is_binary(title) and String.length(title) <= 200),
         {:ok, clean_height} <- validate_height(height) do
      base = %{"type" => "html", "html" => html}
      base = if is_binary(title) and String.trim(title) != "", do: Map.put(base, "title", String.trim(title)), else: base
      {:ok, if(clean_height, do: Map.put(base, "height", clean_height), else: base)}
    else
      {:error, reason} -> {:error, reason}
      false -> {:error, "html attachment requires non-empty html up to 200 KB"}
    end
  end

  defp normalize_attachment(_other) do
    {:error, "unsupported attachment type (expected app_embed or html)"}
  end

  defp cast_uuid(val, msg) when is_binary(val) do
    case Ecto.UUID.cast(val) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, msg}
    end
  end

  defp cast_uuid(_, msg), do: {:error, msg}

  defp validate_height(nil), do: {:ok, nil}
  defp validate_height(h) when is_integer(h) and h >= 60 and h <= 1200, do: {:ok, h}
  defp validate_height(_), do: {:error, "attachment height must be between 60 and 1200"}

  defp encoded_size(term) do
    case Jason.encode(term) do
      {:ok, json} -> byte_size(json)
      _ -> @max_props_bytes + 1
    end
  end
end
