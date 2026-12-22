defmodule Backend.TextCrdt do
  @moduledoc """
  Block text as a Loro CRDT.

  Every block with text owns one Loro document, stored in `blocks.text_state`. Each change also
  renders `blocks.text` (plain text for queries) and `blocks.text_spans` (formatted spans for
  display). Functions return those fields plus `blocks.text_versions`.

  The Loro history is only kept to merge online edits still on their way, and is trimmed on write
  (`Backend.Workspaces.HistorySettings`):

  - `text_versions` records the document's version with the time the server saw it, at most one
    entry per 1/60 of the window, so the list stays short.
  - History older than `text_history_window_seconds` is dropped at the newest recorded version
    before the window.
  - A state still over `text_state_max_bytes` keeps only the last 5 minutes.

  Updates built on dropped history fail with `:missing_dependencies`.
  """

  alias Backend.TextCrdt.Native
  alias Backend.Workspaces.HistorySettings

  @limits {256 * 1024, 100_000, 4 * 1024 * 1024}

  # A trim always keeps this much history, so edits in flight still merge.
  @min_history_seconds 300

  @type text :: %{text_state: binary() | nil, text_versions: [version()]} | nil
  @type version :: %{String.t() => integer() | String.t()}
  @type fields :: %{
          text_state: binary(),
          text: String.t(),
          text_spans: list(),
          text_versions: [version()]
        }
  @type error ::
          :missing_dependencies | :invalid | :too_large | :unknown_container | :unknown_style

  @doc "Merges a client update (or a full snapshot) into the block's text, which may be `nil`."
  @spec merge(text(), binary(), HistorySettings.t()) :: {:ok, fields()} | {:error, error()}
  def merge(text, update, settings) do
    text |> state() |> Native.merge(update, @limits) |> fields(text, settings)
  end

  @doc "Sets the text by diffing against the block's current text, which may be `nil`."
  @spec put_plain_text(text(), String.t(), HistorySettings.t()) :: fields()
  def put_plain_text(text \\ nil, plain, settings \\ HistorySettings.defaults()) do
    case text |> state() |> Native.set_plain_text(plain, @limits) |> fields(text, settings) do
      {:ok, fields} -> fields
      {:error, reason} -> raise ArgumentError, "invalid block text: #{reason}"
    end
  end

  @doc """
  The update that turns the block's text (a state, or `nil`) into `spans`, changing only what
  differs, so it merges like any edit. Used to restore earlier text.
  """
  @spec spans_update(binary() | nil, [map()]) :: {:ok, binary()} | {:error, error()}
  def spans_update(state, spans), do: Native.spans_update(state, Jason.encode!(spans), @limits)

  @doc """
  Adds `version` (seen at `now`) to `versions` and picks the version to trim at, if any.
  Returns the versions to keep and the version to trim at (base64) or `nil`.
  """
  @spec record_version([version()], binary(), integer(), non_neg_integer(), HistorySettings.t()) ::
          {[version()], String.t() | nil}
  def record_version(versions, version, now, state_size, settings) do
    window = settings.text_history_window_seconds
    spacing = max(div(window, 60), 1)

    versions =
      case List.last(versions) do
        %{"at" => at} when now - at < spacing -> versions
        _ -> versions ++ [%{"at" => now, "version" => Base.encode64(version)}]
      end

    keep_since =
      if state_size > settings.text_state_max_bytes,
        do: now - @min_history_seconds,
        else: now - window

    case Enum.split_while(versions, &(&1["at"] <= keep_since)) do
      {[], kept} -> {kept, nil}
      {older, kept} -> {kept, List.last(older)["version"]}
    end
  end

  defp state(nil), do: nil
  defp state(%{text_state: state}), do: state

  defp fields({:ok, {state, text, spans, version}}, previous, settings) do
    versions = if previous, do: Map.get(previous, :text_versions) || [], else: []
    now = System.os_time(:second)
    {versions, trim_at} = record_version(versions, version, now, byte_size(state), settings)

    {:ok,
     %{
       text_state: trim(state, trim_at),
       text: text,
       text_spans: Jason.decode!(spans),
       text_versions: versions
     }}
  end

  defp fields({:error, _reason} = error, _previous, _settings), do: error

  defp trim(state, nil), do: state

  defp trim(state, version) do
    # A version the state no longer has (trimmed further already) leaves it as it is.
    case Native.trim(state, Base.decode64!(version)) do
      {:ok, trimmed} -> trimmed
      {:error, _reason} -> state
    end
  end
end
