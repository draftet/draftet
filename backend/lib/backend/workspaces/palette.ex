defmodule Backend.Workspaces.Palette do
  @moduledoc """
  A workspace's own named colors, offered to everyone in it next to the built-in ones. Those who
  manage the workspace change them.

  Content refers to a color by its id (`Backend.Colors`), so renaming or changing one shows
  everywhere it's used. Colors are archived, not deleted: pickers leave an archived color out,
  what uses it keeps it.
  """
  import Ecto.Query

  alias Backend.Repo
  alias Backend.Workspaces.{Color, Workspace}

  @max_colors 20

  @doc "The palette in its order, archived colors included."
  def list(workspace_id) do
    Repo.all(
      from color in Color,
        where: color.workspace_id == ^workspace_id,
        order_by: [asc: color.position, asc: color.inserted_at, asc: color.id]
    )
  end

  def create(user, workspace_id, attrs) do
    change(workspace_id, fn ->
      with :ok <- check_room(workspace_id) do
        %Color{
          workspace_id: workspace_id,
          created_by: user.id,
          position: next_position(workspace_id)
        }
        |> Color.changeset(attrs)
        |> Repo.insert()
      end
    end)
  end

  @doc "Changes a color's name or value (`attrs`), or archives or restores it (`\"archived\"`)."
  def update(workspace_id, color_id, attrs) do
    change(workspace_id, fn ->
      with %Color{} = color <- get(workspace_id, color_id),
           {:ok, color} <- color |> Color.changeset(attrs) |> Repo.update() do
        archive(color, attrs["archived"])
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  @doc "Puts the colors in the order of `ids`; ones left out follow in the order they had."
  def reorder(workspace_id, ids) do
    change(workspace_id, fn ->
      order = ids |> Enum.with_index() |> Map.new()

      workspace_id
      |> list()
      |> Enum.sort_by(&Map.get(order, &1.id, length(ids)))
      |> Enum.with_index(fn color, position ->
        color |> Ecto.Changeset.change(position: position) |> Repo.update!()
      end)

      {:ok, :reordered}
    end)
  end

  def serialize(%Color{} = color) do
    %{
      id: color.id,
      name: color.name,
      color: color.color,
      archived: color.archived_at != nil
    }
  end

  # One change of a workspace's palette at a time, so the limit and the order hold. Everyone in the
  # workspace gets the new palette.
  defp change(workspace_id, fun) do
    result =
      Repo.transaction(fn ->
        Repo.one!(
          from workspace in Workspace,
            where: workspace.id == ^workspace_id,
            select: workspace.id,
            lock: "FOR UPDATE"
        )

        case fun.() do
          {:ok, _changed} -> workspace_id |> list() |> Enum.map(&serialize/1)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, colors} <- result do
      BackendWeb.Endpoint.broadcast("workspace:#{workspace_id}", "colors_changed", %{
        colors: colors
      })
    end

    result
  end

  defp get(workspace_id, color_id) do
    case Ecto.UUID.cast(color_id) do
      {:ok, id} -> Repo.get_by(Color, id: id, workspace_id: workspace_id)
      :error -> nil
    end
  end

  defp archive(%Color{archived_at: nil} = color, true),
    do: color |> Color.archive_changeset(DateTime.utc_now()) |> Repo.update()

  defp archive(%Color{archived_at: %DateTime{}} = color, false) do
    with :ok <- check_room(color.workspace_id),
         do: color |> Color.archive_changeset(nil) |> Repo.update()
  end

  defp archive(color, _archived), do: {:ok, color}

  defp check_room(workspace_id) do
    live =
      from color in Color,
        where: color.workspace_id == ^workspace_id and is_nil(color.archived_at)

    if Repo.aggregate(live, :count) < @max_colors,
      do: :ok,
      else: {:error, "a workspace can have up to #{@max_colors} colors"}
  end

  defp next_position(workspace_id) do
    (Repo.one(
       from color in Color,
         where: color.workspace_id == ^workspace_id,
         select: max(color.position)
     ) || -1) + 1
  end
end
