defmodule Backend.Search.Document do
  use Ecto.Schema

  @kinds ~w(page table row channel message app agent)
  @sentinel_regex ~r/[\x{0002}\x{0003}]/u

  @primary_key {:id, :string, autogenerate: false}
  @foreign_key_type :binary_id
  schema "search_documents" do
    field :workspace_id, :binary_id
    field :space_id, :binary_id
    field :resource_id, :binary_id
    field :permission_root_id, :binary_id
    field :app_ancestor_id, :binary_id
    field :ancestor_ids, {:array, :binary_id}, default: []
    field :kind, :string
    field :entity_id, :binary_id
    field :title, :string, default: ""
    field :body, :string, default: ""
    field :content_hash, :string
    field :metadata, :map, default: %{}
    field :doc_updated_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds

  def doc_id(kind, entity_id) when is_binary(kind) and is_binary(entity_id) do
    "#{kind}_#{entity_id}"
  end

  def sanitize_text(nil), do: ""

  def sanitize_text(value) when is_binary(value) do
    value
    |> String.replace(@sentinel_regex, "")
    |> String.trim()
  end

  def content_hash(title, body, metadata \\ %{}) do
    payload = :erlang.term_to_binary({title || "", body || "", metadata || %{}})
    :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
  end

  def build(attrs) when is_map(attrs) do
    kind = Map.fetch!(attrs, :kind)
    entity_id = Map.fetch!(attrs, :entity_id)
    title = sanitize_text(Map.get(attrs, :title))
    body = sanitize_text(Map.get(attrs, :body))
    metadata = Map.get(attrs, :metadata) || %{}
    now = DateTime.utc_now()
    doc_updated_at = Map.get(attrs, :doc_updated_at) || now

    %{
      id: doc_id(kind, entity_id),
      workspace_id: Map.fetch!(attrs, :workspace_id),
      space_id: Map.fetch!(attrs, :space_id),
      resource_id: Map.fetch!(attrs, :resource_id),
      permission_root_id: Map.get(attrs, :permission_root_id),
      app_ancestor_id: Map.get(attrs, :app_ancestor_id),
      ancestor_ids: Map.get(attrs, :ancestor_ids) || [Map.fetch!(attrs, :resource_id)],
      kind: kind,
      entity_id: entity_id,
      title: title,
      body: body,
      content_hash: content_hash(title, body, metadata),
      metadata: metadata,
      doc_updated_at: doc_updated_at,
      inserted_at: now,
      updated_at: now
    }
  end
end
