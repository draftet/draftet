defmodule Backend.Agents.Session do
  @moduledoc """
  One conversation with an agent: about a page (`page_id`, with the blocks the person pointed at,
  `block_ids`), not about one, or started by the agent. It works in its `project`'s folder.

  On a page, `mode` `suggest` has the agent change a branch of the page (`branch`) that people
  review and merge; `direct` has it change the page itself.

  `state`: `pending` until the agent takes the first message, `running`, `waiting` (on an
  approval), `idle` once the agent ended the turn, or `failed`. `turn` is that of the last message
  the agent took, `turn_by` its author: the agent works for them, and only they answer its
  approvals. `agent_data` is the agent's own.

  `visibility`: `team` gives everyone who can see the agent full access, or, on a page, follows
  the page; `private` leaves it to the owner and the session's shares.

  `finished_at`: someone marked it finished (`finished_by`): it leaves the lists, the agent lets it
  go and it reaches nothing more. A message reopens it.
  """
  use Ecto.Schema

  @states ~w(pending running waiting idle failed)
  def states, do: @states

  @visibilities ~w(team private)
  def visibilities, do: @visibilities

  @modes ~w(suggest direct)
  def modes, do: @modes

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "agent_sessions" do
    field :title, :string, default: ""
    field :state, :string
    field :turn, :integer, default: 0
    field :agent_data, :map, default: %{}
    field :visibility, :string, default: "team"

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :agent, Backend.Agents.Agent
    belongs_to :starter, Backend.Accounts.WorkspaceUser, foreign_key: :started_by
    belongs_to :page, Backend.Blocks.Block
    belongs_to :turn_person, Backend.Accounts.WorkspaceUser, foreign_key: :turn_by
    field :block_ids, {:array, :binary_id}, default: []
    field :mode, :string, default: "direct"
    belongs_to :branch, Backend.Branches.Branch
    # The agent changed the branch: there is something to review.
    field :suggested, :boolean, default: false
    field :trigger_depth, :integer, default: 0
    belongs_to :trigger, Backend.Agents.Trigger
    field :trigger_row_id, :binary_id
    field :finished_at, :utc_datetime_usec
    belongs_to :finisher, Backend.Accounts.WorkspaceUser, foreign_key: :finished_by

    timestamps(type: :utc_datetime_usec)
  end
end
