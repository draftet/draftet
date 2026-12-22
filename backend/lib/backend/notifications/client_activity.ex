defmodule Backend.Notifications.ClientActivity do
  @moduledoc """
  Cluster-wide in-memory tracking of connected user clients (`:syn` scope `:user_clients`).

  Every `WorkspaceChannel` joins `{workspace_id, user_id}` on connect and updates its metadata
  whenever the browser or mobile app reports visibility, idle time, or active resource changes.
  Zero database writes; entries disappear automatically when sockets disconnect or nodes go down.
  """

  @scope :user_clients
  @viewing_idle_ms 120_000
  @active_elsewhere_idle_ms 180_000
  @grace_delay_seconds 20

  @type client_meta :: %{
          device_id: String.t(),
          platform: String.t(),
          visible: boolean(),
          active_resource_id: String.t() | nil,
          last_active_at: integer()
        }

  @type routing_decision ::
          :suppress
          | {:delay, pos_integer(), [String.t()]}
          | :immediate

  @doc "Registers the current channel process in `:syn` for `{workspace_id, user_id}`."
  def join(workspace_id, user_id, attrs \\ %{}) do
    meta = normalize_meta(attrs)
    :syn.join(@scope, key(workspace_id, user_id), self(), meta)
    meta
  end

  @doc "Updates the metadata of the current channel process."
  def update(workspace_id, user_id, attrs) do
    meta = normalize_meta(attrs)
    :syn.join(@scope, key(workspace_id, user_id), self(), meta)
    meta
  end

  @doc "Lists active client metadata maps for `{workspace_id, user_id}` across the cluster."
  def list(workspace_id, user_id) do
    @scope
    |> :syn.members(key(workspace_id, user_id))
    |> Enum.map(fn {_pid, meta} -> meta end)
  rescue
    _ -> []
  end

  @doc """
  Decides how to route a push notification for `{workspace_id, user_id}` targeting `resource_ids`
  (e.g. `[resource_id, conversation_id, page_id]`).

  Returns:
  - `:suppress` when the user has a visible, recently active client looking at the target resource.
  - `{:delay, seconds, active_device_ids}` when the user is actively using the app elsewhere.
  - `:immediate` when the user has no active visible client (away, backgrounded, idle, or offline).
  """
  @spec decide(String.t(), String.t(), [String.t() | nil], keyword()) :: routing_decision()
  def decide(workspace_id, user_id, target_resource_ids, opts \\ []) do
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    clients = Keyword.get_lazy(opts, :clients, fn -> list(workspace_id, user_id) end)

    targets =
      target_resource_ids
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    viewing_target? =
      Enum.any?(clients, fn client ->
        client.visible and
          is_binary(client.active_resource_id) and
          MapSet.member?(targets, client.active_resource_id) and
          now_ms - client.last_active_at < @viewing_idle_ms
      end)

    cond do
      viewing_target? ->
        :suppress

      true ->
        active_elsewhere =
          Enum.filter(clients, fn client ->
            client.visible and now_ms - client.last_active_at < @active_elsewhere_idle_ms
          end)

        if active_elsewhere != [] do
          device_ids =
            active_elsewhere
            |> Enum.map(& &1.device_id)
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.uniq()

          {:delay, @grace_delay_seconds, device_ids}
        else
          :immediate
        end
    end
  end

  defp key(workspace_id, user_id), do: {workspace_id, user_id}

  defp normalize_meta(attrs) do
    now_ms = System.system_time(:millisecond)

    %{
      device_id: get_string(attrs, [:device_id, "deviceId", "device_id"], ""),
      platform: normalize_platform(get_string(attrs, [:platform, "platform"], "web")),
      visible: get_bool(attrs, [:visible, "visible"], true),
      active_resource_id:
        get_optional_string(attrs, [:active_resource_id, "activeResourceId", "active_resource_id"]),
      last_active_at:
        normalize_timestamp(get_any(attrs, [:last_active_at, "lastActiveAt", "last_active_at"]), now_ms)
    }
  end

  defp normalize_platform(p) when p in ["web", "ios", "android", "desktop"], do: p
  defp normalize_platform(_), do: "web"

  defp normalize_timestamp(ts, _now_ms) when is_integer(ts) and ts > 0, do: ts
  defp normalize_timestamp(_, now_ms), do: now_ms

  defp get_any(map, keys) do
    Enum.find_value(keys, fn k -> Map.get(map, k) end)
  end

  defp get_string(map, keys, default) do
    case get_any(map, keys) do
      v when is_binary(v) -> String.slice(v, 0, 128)
      _ -> default
    end
  end

  defp get_optional_string(map, keys) do
    case get_any(map, keys) do
      v when is_binary(v) and v != "" -> String.slice(v, 0, 128)
      _ -> nil
    end
  end

  defp get_bool(map, keys, default) do
    case get_any(map, keys) do
      v when is_boolean(v) -> v
      _ -> default
    end
  end
end
