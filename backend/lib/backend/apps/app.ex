defmodule Backend.Apps.App do
  @moduledoc """
  An app (`Backend.Apps`): a workspace user (`account_type` app, the same id), whose access is
  the app's, and its page in the tree (`block`, of type `app`), which holds its code.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @network_modes ~w(off allowlist unrestricted)
  @max_allowed_origins 50

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id
  schema "apps" do
    field :network_mode, :string, default: "off"
    field :allowed_origins, {:array, :string}, default: []
    field :allow_external_images, :boolean, default: false
    field :deployment_retention_count, :integer

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :block, Backend.Blocks.Block
    belongs_to :user, Backend.Accounts.WorkspaceUser, foreign_key: :id, define_field: false
    belongs_to :creator, Backend.Accounts.WorkspaceUser, foreign_key: :created_by

    timestamps(type: :utc_datetime_usec)
  end

  def network_modes, do: @network_modes

  def settings_changeset(app, attrs) do
    app
    |> cast(attrs, [
      :network_mode,
      :allowed_origins,
      :allow_external_images,
      :deployment_retention_count
    ])
    |> validate_required([:network_mode, :allowed_origins, :allow_external_images])
    |> validate_inclusion(:network_mode, @network_modes)
    |> validate_number(:deployment_retention_count,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 1000
    )
    |> validate_and_normalize_origins()
  end

  defp validate_and_normalize_origins(changeset) do
    case get_field(changeset, :allowed_origins) do
      origins when is_list(origins) ->
        if length(origins) > @max_allowed_origins do
          add_error(
            changeset,
            :allowed_origins,
            "can contain at most #{@max_allowed_origins} origins"
          )
        else
          case normalize_origins(origins) do
            {:ok, normalized} ->
              put_change(changeset, :allowed_origins, normalized)

            {:error, message} ->
              add_error(changeset, :allowed_origins, message)
          end
        end

      _ ->
        add_error(changeset, :allowed_origins, "must be a list of origins")
    end
  end

  defp normalize_origins(origins) do
    origins
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case normalize_origin(raw) do
        {:ok, origin} -> {:cont, {:ok, [origin | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  @doc """
  Validates and canonicalizes an outbound origin pattern for an app allowlist:
    * `https://example.com` or `https://api.example.com:8443`
    * `https://*.example.com` (wildcard subdomain)
    * `http://example.com` (if explicitly configured for HTTP endpoints)
  Rejects paths, queries, fragments, and userinfo.
  """
  def normalize_origin(raw) when is_binary(raw) do
    trimmed = raw |> String.trim() |> String.trim_trailing("/")

    cond do
      trimmed == "" ->
        {:error, "origin cannot be empty"}

      Regex.match?(~r/^https?:\/\/\*\.[a-z0-9.-]+(:\d+)?$/i, trimmed) ->
        [scheme, rest] = String.split(trimmed, "://", parts: 2)
        scheme = String.downcase(scheme)

        case String.split(rest, ":", parts: 2) do
          [host_pattern] ->
            validate_wildcard_host(scheme, String.downcase(host_pattern), nil)

          [host_pattern, port_str] ->
            case Integer.parse(port_str) do
              {port, ""} when port in 1..65535 ->
                validate_wildcard_host(scheme, String.downcase(host_pattern), port)

              _ ->
                {:error, "invalid port in origin #{inspect(raw)}"}
            end
        end

      true ->
        uri = URI.parse(trimmed)
        scheme = uri.scheme && String.downcase(uri.scheme)

        cond do
          scheme not in ["http", "https"] ->
            {:error, "origin #{inspect(raw)} must use https:// or http://"}

          not is_binary(uri.host) or uri.host == "" ->
            {:error, "origin #{inspect(raw)} must include a hostname"}

          not is_nil(uri.userinfo) ->
            {:error, "origin #{inspect(raw)} must not include credentials"}

          uri.path not in [nil, "", "/"] or not is_nil(uri.query) or not is_nil(uri.fragment) ->
            {:error, "origin #{inspect(raw)} must not include a path, query, or fragment"}

          true ->
            host = String.downcase(uri.host)
            default_port = if scheme == "https", do: 443, else: 80

            port_suffix =
              if is_integer(uri.port) and uri.port != default_port, do: ":#{uri.port}", else: ""

            {:ok, "#{scheme}://#{host}#{port_suffix}"}
        end
    end
  end

  def normalize_origin(_), do: {:error, "each origin must be a string"}

  defp validate_wildcard_host(scheme, "*." <> domain, port) do
    if String.contains?(domain, "*") or not String.contains?(domain, ".") or
         String.starts_with?(domain, ".") or String.ends_with?(domain, ".") do
      {:error, "invalid wildcard origin #{scheme}://*.#{domain}"}
    else
      default_port = if scheme == "https", do: 443, else: 80
      port_suffix = if is_integer(port) and port != default_port, do: ":#{port}", else: ""
      {:ok, "#{scheme}://*.#{domain}#{port_suffix}"}
    end
  end
end
