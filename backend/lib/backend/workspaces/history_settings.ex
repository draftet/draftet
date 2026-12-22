defmodule Backend.Workspaces.HistorySettings do
  @moduledoc """
  How much history a workspace keeps. Values the workspace doesn't set come from the app config.

  - `text_history_window_seconds`: how long block text keeps its Loro history. It's only needed to
    merge online edits still on their way, so it can be short.
  - `text_state_max_bytes`: a block's text state above this is trimmed further, down to the last
    5 minutes of history.
  - `history_window_days`: how far back page history (`Backend.Activities`) reaches.
  """

  import Ecto.Query

  alias Backend.{Limits, Repo}
  alias Backend.Workspaces.Workspace

  @keys [
    :text_history_window_seconds,
    :text_state_max_bytes,
    :history_window_days
  ]

  @minimums %{
    text_history_window_seconds: 5 * 60,
    text_state_max_bytes: 4 * 1024,
    history_window_days: 1
  }

  @type t :: %{
          text_history_window_seconds: pos_integer(),
          text_state_max_bytes: pos_integer(),
          history_window_days: pos_integer()
        }

  @doc "The app's defaults."
  @spec defaults() :: t()
  def defaults do
    config = Application.fetch_env!(:backend, __MODULE__)
    Map.new(@keys, &{&1, Keyword.fetch!(config, &1)})
  end

  @doc "The workspace's settings, defaults filled in and clamped to any workspace plan limit."
  @spec for_workspace(String.t()) :: t()
  def for_workspace(workspace_id) do
    stored =
      Repo.one(from w in Workspace, where: w.id == ^workspace_id, select: w.history_settings) ||
        %{}

    with_defaults(stored, Limits.get(workspace_id, :max_history_window_days))
  end

  @spec with_defaults(map() | nil, pos_integer() | nil) :: t()
  def with_defaults(stored, max_history_window_days \\ nil) do
    stored = stored || %{}

    settings =
      Map.new(defaults(), fn {key, default} ->
        {key, Map.get(stored, Atom.to_string(key), default)}
      end)

    case max_history_window_days do
      cap when is_integer(cap) and cap >= 1 ->
        Map.update!(settings, :history_window_days, &min(&1, cap))

      _ ->
        settings
    end
  end

  @doc """
  Stores the given values (camelCase keys, as in the API). `nil` resets a value to the default.
  """
  @spec update(Workspace.t(), map()) :: {:ok, t()} | {:error, map()}
  def update(%Workspace{} = workspace, params) do
    max_history_days = Limits.get(workspace.id, :max_history_window_days)

    {stored, errors} =
      Enum.reduce(@keys, {workspace.history_settings || %{}, %{}}, fn key, {stored, errors} ->
        param = camelize(key)

        case Map.fetch(params, param) do
          :error ->
            {stored, errors}

          {:ok, nil} ->
            {Map.delete(stored, Atom.to_string(key)), errors}

          {:ok, value} when is_integer(value) ->
            cond do
              value < @minimums[key] ->
                {stored, Map.put(errors, param, ["must be at least #{@minimums[key]}"])}

              key == :history_window_days and is_integer(max_history_days) and
                  value > max_history_days ->
                {stored, Map.put(errors, param, ["cannot exceed #{max_history_days}"])}

              true ->
                {Map.put(stored, Atom.to_string(key), value), errors}
            end

          {:ok, _value} ->
            {stored, Map.put(errors, param, ["must be a whole number"])}
        end
      end)

    if errors == %{} do
      workspace
      |> Ecto.Changeset.change(history_settings: stored)
      |> Repo.update!()

      {:ok, with_defaults(stored, max_history_days)}
    else
      {:error, errors}
    end
  end

  @doc "Settings with camelCase keys, as the API returns them, with the defaults and minimums."
  @spec serialize(t(), pos_integer() | nil) :: map()
  def serialize(settings, max_history_window_days \\ nil) do
    base =
      settings
      |> camelize_keys()
      |> Map.put("defaults", camelize_keys(defaults()))
      |> Map.put("minimums", camelize_keys(@minimums))

    if is_integer(max_history_window_days) do
      Map.put(base, "maximums", %{"historyWindowDays" => max_history_window_days})
    else
      base
    end
  end

  defp camelize_keys(values), do: Map.new(values, fn {key, value} -> {camelize(key), value} end)

  defp camelize(key) do
    [first | rest] = key |> Atom.to_string() |> String.split("_")
    Enum.join([first | Enum.map(rest, &String.capitalize/1)])
  end
end
