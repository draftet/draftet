defmodule BackendWeb.EmojiController do
  @moduledoc "The workspace's custom emoji (`Backend.Emojis`)."
  use BackendWeb, :controller

  alias Backend.{Emojis, Repo}
  alias Backend.Emojis.CustomEmoji

  def index(conn, _params) do
    user = conn.assigns.current_user

    json(conn, %{
      emojis: Enum.map(Emojis.list(user.workspace_id), &Emojis.serialize/1),
      canAdd: Emojis.can_add?(user)
    })
  end

  def create(conn, %{"name" => name, "file" => %Plug.Upload{} = upload}) when is_binary(name) do
    user = conn.assigns.current_user

    if Emojis.can_add?(user) do
      case Emojis.create(user, name, upload) do
        {:ok, emoji} -> conn |> put_status(:created) |> json(%{emoji: Emojis.serialize(emoji)})
        {:error, reason} -> error(conn, reason)
      end
    else
      error(conn, :forbidden)
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{status: "error", error: "name and file are required"})
  end

  def delete(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    with {:ok, _uuid} <- Ecto.UUID.cast(id),
         %CustomEmoji{} = emoji <-
           Repo.get_by(CustomEmoji, id: id, workspace_id: user.workspace_id) do
      if Emojis.can_delete?(user, emoji) do
        :ok = Emojis.delete(emoji)
        send_resp(conn, :no_content, "")
      else
        error(conn, :forbidden)
      end
    else
      _missing ->
        conn |> put_status(:not_found) |> json(%{status: "error", error: "emoji not found"})
    end
  end

  defp error(conn, :forbidden),
    do: conn |> put_status(:forbidden) |> json(%{status: "error", error: "forbidden"})

  defp error(conn, :file_too_large),
    do:
      conn
      |> put_status(:payload_too_large)
      |> json(%{status: "error", error: "file exceeds the upload limit"})

  defp error(conn, :unsupported_media_type),
    do:
      conn
      |> put_status(:unsupported_media_type)
      |> json(%{status: "error", error: "only PNG, JPEG, GIF, and WebP images are supported"})

  defp error(conn, :empty_file),
    do: conn |> put_status(:bad_request) |> json(%{status: "error", error: "file is empty"})

  defp error(conn, %Ecto.Changeset{} = changeset) do
    message =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
      |> Enum.map_join(", ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)

    conn |> put_status(:unprocessable_entity) |> json(%{status: "error", error: message})
  end

  defp error(conn, _reason),
    do:
      conn
      |> put_status(:internal_server_error)
      |> json(%{status: "error", error: "emoji upload failed"})
end
