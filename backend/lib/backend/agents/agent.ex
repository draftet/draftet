defmodule Backend.Agents.Agent do
  @moduledoc """
  An agent: a workspace user (`account_type` agent, the same id) that programs act as through
  OAuth (`Backend.Agents.Grant`), and its page in the tree (`block`, of type `agent`): who can
  view the page may start sessions, who can edit it changes its projects and instructions, who
  manages it connects programs and manages access. Its name is the page's title.

  Access modes:
    * `"shared"` — team agent: reaches only explicitly shared pages/spaces/groups (plus session grants).
    * `"owner_read"` — personal AI: read-only up to `owner_id`'s current permissions.
    * `"owner_suggest"` — personal AI: read up to `owner_id`'s permissions; edits only via suggestion branches.
    * `"owner_edit"` — personal AI: read and edit up to `owner_id`'s current permissions.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @access_modes ~w(shared owner_read owner_suggest owner_edit)

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id
  schema "agents" do
    field :description, :string, default: ""
    field :instructions, :string, default: ""
    field :access_mode, :string, default: "shared"
    field :last_event_sequence, :integer, default: 0
    field :acked_event_sequence, :integer, default: 0
    field :connection_id, :string
    field :connected_at, :utc_datetime_usec

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :block, Backend.Blocks.Block
    belongs_to :user, Backend.Accounts.WorkspaceUser, foreign_key: :id, define_field: false
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by
    belongs_to :owner, Backend.Accounts.WorkspaceUser, foreign_key: :owner_id
    has_many :triggers, Backend.Agents.Trigger

    timestamps(type: :utc_datetime_usec)
  end

  def access_modes, do: @access_modes
  def personal?(%__MODULE__{access_mode: mode}), do: mode in ~w(owner_read owner_suggest owner_edit)

  def changeset(agent, attrs) do
    agent
    |> cast(attrs, [:description, :instructions, :access_mode, :owner_id])
    |> validate_length(:description, max: 1000)
    |> validate_length(:instructions, max: 16_000)
    |> validate_inclusion(:access_mode, @access_modes)
  end
end
