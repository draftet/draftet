defmodule BackendWeb.ColorController do
  @moduledoc "The workspace's own colors (`Backend.Workspaces.Palette`)."
  use BackendWeb, :controller

  alias Backend.{Authz, Repo}
  alias Backend.Workspaces.{Palette, Workspace}

  def index(conn, _params) do
    colors = Palette.list(conn.assigns.current_user.workspace_id)
    json(conn, %{colors: Enum.map(colors, &Palette.serialize/1)})
  end

  def create(conn, params) do
    managing(conn, fn user ->
      Palette.create(user, user.workspace_id, Map.take(params, ["name", "color"]))
    end)
  end

  def update(conn, %{"id" => id} = params) do
    managing(conn, fn user ->
      Palette.update(user.workspace_id, id, Map.take(params, ["name", "color", "archived"]))
    end)
  end

  def reorder(conn, %{"ids" => ids}) when is_list(ids) do
    managing(conn, fn user -> Palette.reorder(user.workspace_id, ids) end)
  end

  def reorder(conn, _params), do: error(conn, :bad_request, "ids are required")

  # The palette changed is always the user's own workspace's.
  defp managing(conn, change) do
    user = conn.assigns.current_user

    if Authz.can?(user, :manage_workspace, Repo.get!(Workspace, user.workspace_id)) do
      case change.(user) do
        {:ok, colors} -> json(conn, %{colors: colors})
        {:error, :not_found} -> error(conn, :not_found, "color not found")
        {:error, reason} -> error(conn, :unprocessable_entity, message(reason))
      end
    else
      error(conn, :forbidden, "forbidden")
    end
  end

  defp message(message) when is_binary(message), do: message

  defp message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn
        {:count, count}, message -> String.replace(message, "%{count}", to_string(count))
        _opt, message -> message
      end)
    end)
    |> Enum.map_join(", ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp error(conn, status, message),
    do: conn |> put_status(status) |> json(%{status: "error", error: message})
end
