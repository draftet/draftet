defmodule Backend.TextCrdtTest do
  use ExUnit.Case, async: true

  alias Backend.TextCrdt
  alias Backend.Workspaces.HistorySettings

  test "text keeps its history for the window and trims it on write" do
    settings = %{HistorySettings.defaults() | text_history_window_seconds: 600}

    # Two versions the server saw 20 and 15 minutes ago; a client still has the first one.
    first = TextCrdt.put_plain_text(nil, "Hello", settings) |> aged(1200)
    second = TextCrdt.put_plain_text(first, "Hello world", settings) |> aged(900)
    old_client_edit = TextCrdt.put_plain_text(first, "Oh Hello", settings).text_state

    # Within the window nothing is trimmed, so the old client's edit still merges.
    assert {:ok, %{text: "Oh Hello world"}} = TextCrdt.merge(second, old_client_edit, settings)

    # The next write drops the history before the newest version older than the window.
    third = TextCrdt.put_plain_text(second, "Hello world!", settings)
    assert [%{"at" => _}] = third.text_versions
    assert {:error, :missing_dependencies} = TextCrdt.merge(third, old_client_edit, settings)

    # Edits made on the kept history still merge.
    current_client_edit = TextCrdt.put_plain_text(third, "Hello world!!", settings).text_state
    assert {:ok, %{text: "Hello world!!"}} = TextCrdt.merge(third, current_client_edit, settings)
  end

  describe "record_version/5" do
    @settings %{
      text_history_window_seconds: 3600,
      text_state_max_bytes: 1000,
      history_window_days: 30
    }

    test "records at most one version per 1/60 of the window" do
      {versions, nil} = TextCrdt.record_version([], "v1", 1_000, 10, @settings)
      {versions, nil} = TextCrdt.record_version(versions, "v2", 1_030, 10, @settings)
      {versions, nil} = TextCrdt.record_version(versions, "v3", 1_060, 10, @settings)

      assert Enum.map(versions, & &1["at"]) == [1_000, 1_060]
    end

    test "trims at the newest version before the window" do
      versions = [entry(0, "a"), entry(100, "b"), entry(5_000, "c")]

      assert {[%{"at" => 5_000}, %{"at" => 5_100}], trim_at} =
               TextCrdt.record_version(versions, "d", 5_100, 10, @settings)

      assert Base.decode64!(trim_at) == "b"
    end

    test "a state over the size limit keeps only the last five minutes" do
      versions = [entry(0, "a"), entry(4_000, "b"), entry(4_600, "c")]

      assert {[%{"at" => 4_600}, %{"at" => 4_800}], trim_at} =
               TextCrdt.record_version(versions, "d", 4_800, 2_000, @settings)

      assert Base.decode64!(trim_at) == "b"
    end
  end

  defp entry(at, version), do: %{"at" => at, "version" => Base.encode64(version)}

  # As if every recorded version was seen `seconds` earlier.
  defp aged(text, seconds),
    do: %{text | text_versions: Enum.map(text.text_versions, &%{&1 | "at" => &1["at"] - seconds})}
end
