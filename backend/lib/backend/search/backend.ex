defmodule Backend.Search.Backend do
  @moduledoc """
  Pluggable backend behaviour for workspace global search (`Backend.Search.Postgres` by default,
  or external engines like `Backend.Search.Meilisearch`).
  """

  @type doc :: map()
  @type scope :: %{
          owner_space_ids: [String.t()],
          edit_space_ids: [String.t()],
          shared_space_ids: [String.t()],
          edit_subtree_ids: [String.t()],
          granted_subtree_ids: [String.t()],
          granted_app_subtree_ids: [String.t()],
          granted_exact_ids: [String.t()],
          empty?: boolean()
        }

  @type hit :: %{
          id: String.t(),
          kind: String.t(),
          entity_id: String.t(),
          resource_id: String.t(),
          space_id: String.t(),
          title: String.t(),
          title_highlight: String.t() | nil,
          snippet: String.t(),
          metadata: map(),
          doc_updated_at: DateTime.t() | String.t() | nil,
          score: number()
        }

  @callback name() :: String.t()
  @callback ensure_ready() :: :ok | {:error, term()}
  @callback upsert(workspace_id :: String.t(), docs :: [doc()]) :: :ok | {:error, term()}
  @callback delete(workspace_id :: String.t(), doc_ids :: [String.t()]) :: :ok | {:error, term()}
  @callback delete_workspace(workspace_id :: String.t()) :: :ok | {:error, term()}
  @callback delete_older_than(workspace_id :: String.t(), cutoff :: DateTime.t()) ::
              :ok | {:error, term()}
  @callback search(
              workspace_id :: String.t(),
              query :: String.t(),
              scope :: scope(),
              opts :: keyword()
            ) :: {:ok, [hit()]} | {:error, term()}
  @callback highlight_hits(
              workspace_id :: String.t(),
              query :: String.t(),
              hits :: [hit()]
            ) :: [hit()]
end
