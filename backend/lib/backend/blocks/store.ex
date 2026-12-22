defmodule Backend.Blocks.Store do
  @moduledoc """
  Block writes made by operations. While a transaction is applied (`recording/1`), every block it
  writes is remembered as it was before its first write and after its last one, which the
  transaction records in the page activities (`Backend.Activities`).
  """

  alias Backend.Blocks.Block
  alias Backend.Repo

  @key {__MODULE__, :writes}

  @doc "Runs `fun` and returns its result with `%{block_id => {before, after}}` for the blocks it wrote."
  def recording(fun) do
    previous = Process.put(@key, %{})

    try do
      result = fun.()
      {result, Process.get(@key)}
    after
      if previous, do: Process.put(@key, previous), else: Process.delete(@key)
    end
  end

  def insert!(%Ecto.Changeset{data: %Block{}} = changeset) do
    block = Repo.insert!(changeset)
    record(block.id, nil, block)
    block
  end

  def update!(%Ecto.Changeset{data: %Block{} = old} = changeset) do
    block = Repo.update!(changeset)
    record(block.id, old, block)
    block
  end

  defp record(block_id, old, new) do
    case Process.get(@key) do
      nil ->
        :ok

      writes ->
        first =
          case Map.fetch(writes, block_id) do
            {:ok, {first, _new}} -> first
            :error -> old
          end

        Process.put(@key, Map.put(writes, block_id, {first, new}))
    end
  end
end
