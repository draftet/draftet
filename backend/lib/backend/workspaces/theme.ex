defmodule Backend.Workspaces.Theme do
  @moduledoc """
  The colors the app is shown in. A workspace has a theme; each user can override it.

  A theme is either:

  - `%{"kind" => "system"}`: the app's light or dark theme, following the device.
  - `%{"kind" => "custom", "background" => "#rrggbb", "accent" => "#rrggbb", "contrast" => 0..100}`:
    the client derives every other color from these (`apps/web/src/theme.mjs`).

  `nil` means: the workspace follows the device; a user follows the workspace.
  """

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  @type t :: map() | nil

  @doc "The workspace's theme and the user's override, as the client needs them."
  @spec for_user(WorkspaceUser.t()) :: %{workspace: t(), user: t()}
  def for_user(%WorkspaceUser{} = user) do
    workspace = Repo.get!(Workspace, user.workspace_id)
    %{workspace: workspace.theme, user: user.theme}
  end

  @spec put_workspace_theme(Workspace.t(), term()) :: {:ok, t()} | {:error, String.t()}
  def put_workspace_theme(%Workspace{} = workspace, theme) do
    with {:ok, theme} <- normalize(theme) do
      workspace |> Ecto.Changeset.change(theme: theme) |> Repo.update!()
      {:ok, theme}
    end
  end

  @spec put_user_theme(WorkspaceUser.t(), term()) :: {:ok, t()} | {:error, String.t()}
  def put_user_theme(%WorkspaceUser{} = user, theme) do
    with {:ok, theme} <- normalize(theme) do
      user |> Ecto.Changeset.change(theme: theme) |> Repo.update!()
      {:ok, theme}
    end
  end

  @doc "Checks a theme from the API and keeps only its known fields."
  @spec normalize(term()) :: {:ok, t()} | {:error, String.t()}
  def normalize(nil), do: {:ok, nil}
  def normalize(%{"kind" => "system"}), do: {:ok, %{"kind" => "system"}}

  def normalize(%{"kind" => "custom", "background" => background, "accent" => accent} = theme) do
    contrast = Map.get(theme, "contrast", 30)

    cond do
      not hex_color?(background) ->
        {:error, "background must be a color like #1a1b26"}

      not hex_color?(accent) ->
        {:error, "accent must be a color like #7aa2f7"}

      not (is_integer(contrast) and contrast in 0..100) ->
        {:error, "contrast must be 0 to 100"}

      true ->
        {:ok,
         %{
           "kind" => "custom",
           "background" => String.downcase(background),
           "accent" => String.downcase(accent),
           "contrast" => contrast
         }}
    end
  end

  def normalize(_theme), do: {:error, "unknown theme"}

  defp hex_color?(value), do: is_binary(value) and Regex.match?(~r/^#[0-9a-fA-F]{6}$/, value)
end
