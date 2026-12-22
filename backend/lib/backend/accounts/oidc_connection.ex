defmodule Backend.Accounts.OidcConnection do
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(draft active disabled)
  @allowed_claim_keys ~w(email email_verified name picture groups)
  @allowed_auth_param_keys ~w(prompt max_age acr_values)
  @allowed_prompts ~w(none login consent select_account)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "workspace_oidc_connections" do
    field :name, :string
    field :status, :string, default: "draft"
    field :jit_provisioning, :boolean, default: false
    field :sync_profile_on_login, :boolean, default: true
    field :issuer, :string
    field :client_id, :string
    field :encrypted_client_secret, :binary
    field :scopes, {:array, :string}, default: ["openid", "email", "profile"]
    field :claim_mappings, :map, default: %{}
    field :auth_params, :map, default: %{}
    field :rp_initiated_logout, :boolean, default: false
    field :end_session_endpoint, :string
    field :last_tested_at, :utc_datetime_usec
    field :last_test_error, :string

    belongs_to :workspace, Backend.Workspaces.Workspace
    belongs_to :last_tested_by, Backend.Accounts.WorkspaceUser
    has_many :group_mappings, Backend.Accounts.OidcGroupMapping, foreign_key: :connection_id

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(connection, attrs, opts \\ []) do
    connection
    |> cast(attrs, [
      :name,
      :status,
      :jit_provisioning,
      :sync_profile_on_login,
      :issuer,
      :client_id,
      :encrypted_client_secret,
      :scopes,
      :claim_mappings,
      :auth_params,
      :rp_initiated_logout,
      :end_session_endpoint,
      :last_tested_at,
      :last_test_error,
      :last_tested_by_id
    ])
    |> update_change(:issuer, &String.trim_trailing(&1, "/"))
    |> normalize_end_session_endpoint()
    |> normalize_scopes()
    |> normalize_claim_mappings()
    |> normalize_auth_params()
    |> validate_required([:workspace_id, :name, :scopes])
    |> maybe_validate_configuration(opts[:require_configuration] == true)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:name, min: 1, max: 80)
    |> validate_issuer()
    |> validate_end_session_endpoint()
    |> validate_claim_mappings()
    |> validate_auth_params()
    |> validate_length(:client_id, min: 1, max: 500)
    |> validate_length(:scopes, min: 1, max: 20)
    |> unique_constraint([:workspace_id, :name])
  end

  defp maybe_validate_configuration(changeset, true),
    do: validate_required(changeset, [:issuer, :client_id, :encrypted_client_secret])

  defp maybe_validate_configuration(changeset, false), do: changeset

  defp normalize_end_session_endpoint(changeset) do
    update_change(changeset, :end_session_endpoint, fn value ->
      case value do
        v when is_binary(v) ->
          trimmed = String.trim(v)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end
    end)
  end

  defp normalize_scopes(changeset) do
    update_change(changeset, :scopes, fn scopes ->
      scopes
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> then(fn values -> if "openid" in values, do: values, else: ["openid" | values] end)
      |> Enum.uniq()
    end)
  end

  defp normalize_claim_mappings(changeset) do
    update_change(changeset, :claim_mappings, fn
      map when is_map(map) ->
        Enum.reduce(map, %{}, fn {k, v}, acc ->
          key = to_string(k)

          if key in @allowed_claim_keys and is_binary(v) do
            trimmed = String.trim(v)
            if trimmed != "", do: Map.put(acc, key, trimmed), else: acc
          else
            acc
          end
        end)

      _ ->
        %{}
    end)
  end

  defp normalize_auth_params(changeset) do
    update_change(changeset, :auth_params, fn
      map when is_map(map) ->
        Enum.reduce(map, %{}, fn {k, v}, acc ->
          key = to_string(k)

          cond do
            key not in @allowed_auth_param_keys ->
              acc

            key == "max_age" and is_integer(v) ->
              Map.put(acc, key, Integer.to_string(v))

            is_binary(v) ->
              trimmed = String.trim(v)
              if trimmed != "", do: Map.put(acc, key, trimmed), else: acc

            true ->
              acc
          end
        end)

      _ ->
        %{}
    end)
  end

  defp validate_claim_mappings(changeset) do
    validate_change(changeset, :claim_mappings, fn :claim_mappings, mappings ->
      invalid =
        Enum.any?(mappings, fn {_key, value} ->
          not is_binary(value) or byte_size(value) > 120 or String.contains?(value, ["\r", "\n"])
        end)

      if invalid, do: [claim_mappings: "contains an invalid claim name"], else: []
    end)
  end

  defp validate_auth_params(changeset) do
    validate_change(changeset, :auth_params, fn :auth_params, params ->
      errors = []

      errors =
        case Map.get(params, "prompt") do
          nil ->
            errors

          prompt ->
            tokens = String.split(prompt, ~r/\s+/, trim: true)

            if tokens != [] and Enum.all?(tokens, &(&1 in @allowed_prompts)),
              do: errors,
              else: [
                {:auth_params, "prompt must contain only none, login, consent, or select_account"}
                | errors
              ]
        end

      errors =
        case Map.get(params, "max_age") do
          nil ->
            errors

          raw ->
            case Integer.parse(raw) do
              {int, ""} when int >= 0 and int <= 31_536_000 ->
                errors

              _ ->
                [{:auth_params, "max_age must be a non-negative number of seconds"} | errors]
            end
        end

      errors =
        case Map.get(params, "acr_values") do
          nil ->
            errors

          acr ->
            if byte_size(acr) <= 256 and not String.contains?(acr, ["\r", "\n"]),
              do: errors,
              else: [{:auth_params, "acr_values must be at most 256 characters"} | errors]
        end

      errors
    end)
  end

  defp validate_issuer(changeset) do
    validate_change(changeset, :issuer, fn :issuer, issuer ->
      if safe_endpoint_url?(issuer, allow_query: false),
        do: [],
        else: [issuer: "must be an HTTPS issuer URL without a query or fragment"]
    end)
  end

  defp validate_end_session_endpoint(changeset) do
    validate_change(changeset, :end_session_endpoint, fn :end_session_endpoint, url ->
      if safe_endpoint_url?(url, allow_query: true),
        do: [],
        else: [end_session_endpoint: "must be an HTTPS URL without a fragment"]
    end)
  end

  def safe_endpoint_url?(url, opts \\ []) when is_binary(url) do
    Backend.Accounts.OidcHttp.validate_url(url, opts) == :ok
  end
end
