defmodule Backend.Operations.Operation do
  use Ecto.Schema
  import Ecto.Changeset

  schema "operations" do
    field :index, :integer
    field :command, :string
    field :pointer, :map
    field :path, {:array, :string}, default: []
    field :args, :map

    belongs_to :transaction, Backend.Operations.Transaction, type: :binary_id
  end

  def changeset(operation, attrs) do
    operation
    |> cast(attrs, [:transaction_id, :index, :command, :pointer, :path, :args])
    |> validate_required([:transaction_id, :index, :command, :pointer, :path, :args])
    |> unique_constraint([:transaction_id, :index])
  end
end
