defmodule Backend.Apps do
  @moduledoc """
  Apps: a page of type `app` holds:
    * `functions` — one ES module of Convex-style `query` / `mutation` functions (`Backend.Functions`);
    * `ui` — named self-contained HTML UI bundles (`%{entry => html}`), optional for headless external apps;
    * `tables` — bound tables (`[%{"alias" => ..., "tableId" => ...}]`), either owned by the app
      (in its child `database` block) or linked from workspace databases.

  Each app has a workspace service user (`account_type == "app"`) that automatically has full
  access to the app's owned database and can be granted access to linked workspace databases.
  All reads and writes go through the app's functions with `ctx.db` and `ctx.auth`.
  """

  import Ecto.Query
  require Logger

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Apps.{App, Blobs, Deployment, Key}
  alias Backend.Blocks.Block
  alias Backend.{Authz, PageWrites, Permissions, Repo, Tables, TextCrdt, Workspaces}
  alias Backend.Tables.{Field, RowIndexes}
  alias Backend.Workspaces.Workspace

  defmodule SchemaConflictError do
    defexception [:message]
  end

  @token_bytes 32
  @protected_field_types [
    :title,
    :created_time,
    :created_by,
    :last_edited_time,
    :last_edited_by,
    :unique_id
  ]

  ## Authorization helpers

  @doc """
  Whether `actor` may develop/update `app_block` (deploy functions/UI, bind tables, rollback):
  requires both workspace-level `:manage_apps` and `:edit_content` on the app page.
  """
  def can_edit_app?(actor, %Block{type: :app} = block) do
    Authz.can?(actor, :manage_apps, %Workspace{id: block.workspace_id}) and
      Authz.can?(actor, :edit_content, block)
  end

  @doc """
  Whether `actor` may manage keys on `app_block`: requires both workspace-level `:manage_apps`
  and `:manage_resource` on the app page.
  """
  def can_manage_app?(actor, %Block{type: :app} = block) do
    Authz.can?(actor, :manage_apps, %Workspace{id: block.workspace_id}) and
      Authz.can?(actor, :manage_resource, block)
  end

  ## Lifecycle

  @doc """
  Makes the app of a new app page (`Backend.Operations.Apply`): a workspace user named as the
  page, without access to external databases until shared with it.
  """
  def create_for_block!(%Block{type: :app} = block, actor_id) do
    user =
      %WorkspaceUser{workspace_id: block.workspace_id}
      |> WorkspaceUser.registration_changeset(%{
        name: app_name(block),
        email: "app-#{Ecto.UUID.generate()}@apps.invalid",
        account_type: "app",
        source: "manual",
        status: "active",
        joined_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    Repo.insert!(%App{
      id: user.id,
      workspace_id: block.workspace_id,
      block_id: block.id,
      created_by: actor_id
    })
  end

  @doc "The app's name follows its page's title."
  def rename_for_block!(%Block{type: :app} = block) do
    name = app_name(block)

    Repo.update_all(
      from(u in WorkspaceUser,
        join: app in App,
        on: app.id == u.id,
        where: app.block_id == ^block.id and u.name != ^name
      ),
      set: [name: name, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  defp app_name(%Block{text: text}) do
    case text |> to_string() |> String.trim() do
      "" -> "Untitled app"
      name -> String.slice(name, 0, 100)
    end
  end

  ## Lookup & access

  @doc "The apps `user` may use, by name."
  def list_apps(user) do
    apps = active_apps_in_workspace(user.workspace_id)
    Authz.with_cache(fn -> Enum.filter(apps, &Authz.can?(user, :view, &1.block)) end)
  end

  @doc "The apps `user` may embed onto pages (`:share_resource` on the app page), by name."
  def list_embeddable_apps(user) do
    apps = active_apps_in_workspace(user.workspace_id)
    Authz.with_cache(fn -> Enum.filter(apps, &Authz.can?(user, :share_resource, &1.block)) end)
  end

  defp active_apps_in_workspace(workspace_id) do
    Repo.all(
      from app in App,
        join: app_user in assoc(app, :user),
        join: block in assoc(app, :block),
        where:
          app.workspace_id == ^workspace_id and app_user.status == "active" and
            block.alive,
        order_by: [asc: fragment("lower(?)", app_user.name)],
        preload: [user: app_user, block: block]
    )
  end

  @doc """
  The app of the page `app_id`, for `caller`, who may use it directly (`:view` on the app page)
  or through an embedded block (`embed_block_id: id`, requiring `:view` on an alive `app_embed`
  pointing to `app_id` whose ancestor pages are alive): `{:ok, %{block, user}}` (with `:embed`
  when authorized only via the embed), `:forbidden`, or `{:error, message}`.
  """
  def open(caller, app_id, opts \\ []) do
    embed_block_id = Keyword.get(opts, :embed_block_id)

    with {:ok, _} <- Ecto.UUID.cast(app_id),
         {%Block{type: :app, alive: true} = block, %WorkspaceUser{status: "active"} = user,
          %App{} = app} <-
           fetch_app_pair(app_id),
         true <- block.workspace_id == caller.workspace_id do
      cond do
        Authz.can?(caller, :view, block) ->
          {:ok, %{block: block, user: user, app: app}}

        embed = valid_embed_for_caller(caller, block.id, embed_block_id) ->
          {:ok, %{block: block, user: user, app: app, embed: embed}}

        true ->
          :forbidden
      end
    else
      _ -> {:error, "No such app"}
    end
  end

  defp valid_embed_for_caller(caller, app_block_id, embed_block_id)
       when is_binary(embed_block_id) do
    case Ecto.UUID.cast(embed_block_id) do
      {:ok, _} ->
        valid_block_embed_for_caller(caller, app_block_id, embed_block_id) ||
          valid_message_embed_for_caller(caller, app_block_id, embed_block_id)

      :error ->
        nil
    end
  end

  defp valid_embed_for_caller(_caller, _app_block_id, _embed_block_id), do: nil

  defp valid_block_embed_for_caller(caller, app_block_id, embed_block_id) do
    with %Block{type: :app_embed, alive: true} = embed <-
           fetch_embed_block(caller.workspace_id, embed_block_id),
         true <- embed.properties["appId"] == app_block_id,
         true <- ancestors_alive?(embed),
         true <- Authz.can?(caller, :view, embed) do
      %{entry: embed.properties["entry"] || "main"}
    else
      _ -> nil
    end
  end

  defp valid_message_embed_for_caller(caller, app_block_id, message_id) do
    with %Backend.Messages.Message{deleted_at: nil} = msg <-
           fetch_embed_message(caller.workspace_id, message_id),
         %{"type" => "app_embed", "appId" => ^app_block_id} = attachment <-
           Enum.find(msg.attachments || [], fn
             %{"type" => "app_embed", "appId" => ^app_block_id} -> true
             _ -> false
           end),
         %Backend.Messages.Conversation{} = conv <- Authz.load_conversation(msg.conversation_id),
         true <- Authz.can_conversation?(caller, :view, conv) do
      %{entry: attachment["entry"] || "main"}
    else
      _ -> nil
    end
  end

  defp fetch_embed_block(workspace_id, embed_block_id) do
    Backend.Functions.Cache.kept({:embed_block, workspace_id, embed_block_id}, fn ->
      Repo.get_by(Block, id: embed_block_id, workspace_id: workspace_id)
    end)
  end

  defp fetch_embed_message(workspace_id, message_id) do
    Backend.Functions.Cache.kept({:embed_message, workspace_id, message_id}, fn ->
      Repo.get_by(Backend.Messages.Message, id: message_id, workspace_id: workspace_id)
    end)
  end

  defp ancestors_alive?(%Block{} = block) do
    Backend.Functions.Cache.kept({:block_ancestors_alive?, block.workspace_id, block.id}, fn ->
      do_ancestors_alive?(block.workspace_id, block.parent_id, MapSet.new([block.id]))
    end)
  end

  defp do_ancestors_alive?(_workspace_id, nil, _seen), do: true

  defp do_ancestors_alive?(workspace_id, parent_id, seen) do
    if MapSet.member?(seen, parent_id) do
      false
    else
      case Repo.one(
             from b in Block,
               where: b.id == ^parent_id and b.workspace_id == ^workspace_id,
               select: {b.alive, b.parent_id}
           ) do
        {true, next_parent_id} ->
          do_ancestors_alive?(workspace_id, next_parent_id, MapSet.put(seen, parent_id))

        _ ->
          false
      end
    end
  end

  @doc """
  Opens `app_id` authorized by an external `server` key (`Backend.Apps.Key`).
  Server keys have full server-side access to the app (including `internal` functions) and run
  with `ctx.auth == nil` — clearly distinct from per-user OAuth external clients.
  """
  def open_for_key(%Key{kind: "server", revoked_at: nil} = key, app_id) do
    with true <- key.app_block_id == app_id,
         {%Block{type: :app, alive: true} = block, %WorkspaceUser{status: "active"} = user,
          %App{} = app} <-
           fetch_app_pair(app_id),
         true <- block.workspace_id == key.workspace_id do
      {:ok, %{block: block, user: user, app: app}, nil}
    else
      false -> :forbidden
      _ -> {:error, "No such app"}
    end
  end

  def open_for_key(_key, _app_id), do: :forbidden

  defp fetch_app_pair(app_id) do
    Backend.Functions.Cache.fetch({:app, app_id}, fn ->
      Repo.one(
        from(block in Block,
          join: app in App,
          on: app.block_id == block.id,
          join: user in WorkspaceUser,
          on: user.id == app.id,
          where: block.id == ^app_id,
          select: {block, user, app}
        )
      )
    end)
  end

  def get_app_with_user!(workspace_id, app_id) do
    Repo.one!(
      from(block in Block,
        join: app in App,
        on: app.block_id == block.id,
        join: user in WorkspaceUser,
        on: user.id == app.id,
        where:
          block.id == ^app_id and block.workspace_id == ^workspace_id and block.type == :app and
            block.alive == true and user.status == "active",
        select: {block, user}
      )
    )
  end

  def get_app_record!(workspace_id, app_block_id) do
    Repo.one!(
      from(app in App,
        where: app.workspace_id == ^workspace_id and app.block_id == ^app_block_id
      )
    )
  end

  def get_app_by_service_user_id(user_id) when is_binary(user_id) do
    Repo.get(App, user_id)
  end

  def get_app_by_service_user_id(_), do: nil

  def serialize_settings(%App{} = app) do
    %{
      networkMode: app.network_mode || "off",
      allowedOrigins: app.allowed_origins || [],
      allowExternalImages: app.allow_external_images == true,
      deploymentRetentionCount: app.deployment_retention_count
    }
  end

  @doc """
  Updates network, UI image policy, and deployment retention settings on an app.
  Requires `can_manage_app?/2`. When `deploymentRetentionCount` is set, older deployments
  beyond the retention count are pruned immediately.
  """
  def update_settings!(actor, %Block{type: :app} = block, params) when is_map(params) do
    unless can_manage_app?(actor, block), do: raise(BackendWeb.ForbiddenError)

    app = get_app_record!(block.workspace_id, block.id)

    attrs =
      %{}
      |> maybe_put_setting(:network_mode, params, ["networkMode", "network_mode"])
      |> maybe_put_setting(:allowed_origins, params, ["allowedOrigins", "allowed_origins"])
      |> maybe_put_setting(:allow_external_images, params, [
        "allowExternalImages",
        "allow_external_images"
      ])
      |> maybe_put_setting(:deployment_retention_count, params, [
        "deploymentRetentionCount",
        "deployment_retention_count"
      ])

    updated =
      app
      |> App.settings_changeset(attrs)
      |> Repo.update!()

    if is_integer(updated.deployment_retention_count) do
      prune_deployments!(block.id, updated.deployment_retention_count)
    end

    Backend.Functions.Cache.bump!(block.workspace_id)
    updated
  end

  defp maybe_put_setting(acc, key, params, keys) do
    case Enum.find(keys, &Map.has_key?(params, &1)) do
      nil -> acc
      found -> Map.put(acc, key, Map.get(params, found))
    end
  end

  ## Properties helpers

  @doc "The tables bound to an app: `[%{\"alias\" => ..., \"tableId\" => ...}]`."
  def bound_tables(%Block{properties: properties}) do
    case properties["tables"] do
      tables when is_list(tables) ->
        Enum.filter(tables, fn
          %{"alias" => a, "tableId" => id} when is_binary(a) and is_binary(id) -> true
          _ -> false
        end)

      _ ->
        []
    end
  end

  @doc "SHA-256 hash of the app's active `functions` bundle, or `nil` when none."
  def functions_hash(%Block{properties: properties}) do
    case properties["functionsHash"] do
      hash when is_binary(hash) and hash != "" -> hash
      _ -> nil
    end
  end

  @doc "Fetches the active `functions` JS source of an app from content-addressed blob storage."
  def fetch_functions_source(%Block{workspace_id: workspace_id, properties: properties}) do
    case properties["functionsHash"] do
      hash when is_binary(hash) and hash != "" ->
        Blobs.fetch_blob(workspace_id, hash)

      _ ->
        {:ok, ""}
    end
  end

  @doc "The active `functions` JS source of an app; raises if the referenced blob is unreadable."
  def functions_source(%Block{} = block) do
    case fetch_functions_source(block) do
      {:ok, src} -> src
      {:error, reason} -> raise "App functions bundle unavailable: #{inspect(reason)}"
    end
  end

  @doc "Sorted UI entry names on an app without reading HTML blobs from storage."
  def ui_entry_names(%Block{properties: properties}) do
    case properties["uiHashes"] do
      hashes when is_map(hashes) and map_size(hashes) > 0 ->
        hashes |> Map.keys() |> Enum.sort()

      _ ->
        []
    end
  end

  @doc "Fetches named UI bundles on an app: `{:ok, %{entry => html}}` or `{:error, reason}`."
  def fetch_ui_entries(%Block{workspace_id: workspace_id, properties: properties}) do
    case properties["uiHashes"] do
      hashes when is_map(hashes) and map_size(hashes) > 0 ->
        Blobs.fetch_ui_entries(workspace_id, hashes)

      _ ->
        {:ok, %{}}
    end
  end

  @doc "Named UI bundles on an app: `%{entry => html}`; raises if any referenced blob is unreadable."
  def ui_entries(%Block{} = block) do
    case fetch_ui_entries(block) do
      {:ok, ui} -> ui
      {:error, reason} -> raise "App UI bundle unavailable: #{inspect(reason)}"
    end
  end

  @doc "Reads a deployment's `functions` source from blob storage; raises if unreadable."
  def deployment_functions(%Deployment{workspace_id: workspace_id, functions_blob_hash: hash}) do
    case hash do
      h when is_binary(h) and h != "" -> Blobs.fetch_blob!(workspace_id, h)
      _ -> ""
    end
  end

  @doc "Reads a deployment's `ui` map from blob storage; raises if any entry is unreadable."
  def deployment_ui(%Deployment{workspace_id: workspace_id, ui_blob_hashes: hashes}) do
    if is_map(hashes) and map_size(hashes) > 0 do
      case Blobs.fetch_ui_entries(workspace_id, hashes) do
        {:ok, ui} -> ui
        {:error, reason} -> raise "Deployment UI bundle unavailable: #{inspect(reason)}"
      end
    else
      %{}
    end
  end

  @doc """
  If `table_id` is owned directly by an app (`table.parent_id == app.id`), returns that app's
  block id; otherwise `nil`. App-owned tables have code-only schemas (locked in the UI and
  read-only for other apps).
  """
  def owning_app_id(workspace_id, table_id)
      when is_binary(workspace_id) and is_binary(table_id) do
    case Ecto.UUID.cast(table_id) do
      {:ok, _} ->
        Repo.one(
          from t in Block,
            join: app in Block,
            on: app.id == t.parent_id and app.workspace_id == t.workspace_id,
            where:
              t.id == ^table_id and t.workspace_id == ^workspace_id and t.type == :table and
                app.type == :app and app.alive == true,
            select: app.id,
            limit: 1
        )

      :error ->
        nil
    end
  end

  def owning_app_id(_workspace_id, _table_id), do: nil

  @doc """
  Deterministic SHA-256 hex digest of a table's live schema (alive fields, their types and
  alive option names, and named indexes with field names and directions). Row edits do not
  change this hash; any schema or index edit does.
  """
  def table_schema_hash(workspace_id, table_id) do
    {_raw, fields} = Tables.sync_fields(workspace_id, table_id)
    indexes = RowIndexes.list(table_id)
    compute_schema_hash(fields, indexes)
  end

  defp compute_schema_hash(fields, indexes) do
    field_names_by_id = Map.new(fields, &{&1.id, &1.name})

    canonical_fields =
      fields
      |> Enum.map(fn f ->
        opts =
          (f.options || [])
          |> Enum.map(& &1.name)
          |> Enum.sort()

        [f.name, Atom.to_string(f.type), opts]
      end)
      |> Enum.sort_by(&hd/1)

    canonical_indexes =
      indexes
      |> Enum.map(fn idx ->
        cols =
          idx
          |> RowIndexes.spec()
          |> RowIndexes.public_spec()
          |> Map.get(:fields, [])
          |> Enum.map(fn %{fieldId: fid, direction: dir} ->
            [Map.get(field_names_by_id, fid, fid), dir]
          end)

        [idx.name, cols]
      end)
      |> Enum.sort_by(&hd/1)

    :crypto.hash(:sha256, Jason.encode!([canonical_fields, canonical_indexes]))
    |> Base.encode16(case: :lower)
  end

  ## Describing & Dashboard state

  @doc """
  What a page or embed showing the app needs, for `caller`:
  `{:ok, %{id, name, ui, entries, canEdit, canManage, canEmbed, groups}}`.

  When authorized only via `embed_block_id`, only the single UI entry configured on that embed is
  returned so callers cannot discover or open other entries on the app.
  """
  def describe(caller, app_id, opts \\ []) do
    case open(caller, app_id, opts) do
      {:ok, %{block: block, app: app, embed: embed}} ->
        case fetch_ui_entries(block) do
          {:ok, all_ui} ->
            entry = embed.entry

            ui =
              case Map.fetch(all_ui, entry) do
                {:ok, html} -> %{entry => html}
                :error -> %{}
              end

            {:ok,
             %{
               id: block.id,
               name: block.text || "",
               ui: ui,
               entries: ui |> Map.keys() |> Enum.sort(),
               canEdit: false,
               canManage: false,
               canEmbed: false,
               allowExternalImages: app.allow_external_images == true,
               groups: Backend.Permissions.list_user_groups(caller)
             }}

          {:error, reason} ->
            Logger.error("Failed to fetch UI blobs for app #{block.id}: #{inspect(reason)}")
            {:error, "App UI bundle is temporarily unavailable"}
        end

      {:ok, %{block: block, app: app}} ->
        case fetch_ui_entries(block) do
          {:ok, ui} ->
            {:ok,
             %{
               id: block.id,
               name: block.text || "",
               ui: ui,
               entries: ui |> Map.keys() |> Enum.sort(),
               canEdit: Authz.can?(caller, :edit_content, block),
               canManage: Authz.can?(caller, :manage_resource, block),
               canEmbed: Authz.can?(caller, :share_resource, block),
               allowExternalImages: app.allow_external_images == true,
               groups: Backend.Permissions.list_user_groups(caller)
             }}

          {:error, reason} ->
            Logger.error("Failed to fetch UI blobs for app #{block.id}: #{inspect(reason)}")
            {:error, "App UI bundle is temporarily unavailable"}
        end

      other ->
        other
    end
  end

  @doc """
  Full Convex-style dashboard & CLI schema payload for an app: bound tables (with fields,
  options, named indexes, `schemaHash`, ownership info, and access status), exported functions,
  deployments, and keys.

  Optional `opts`:
    * `:extra_table_ids` — additional workspace table IDs to describe under `:extraTables`
      (used by `draftet-app codegen` / `draftet-app deploy` when an external table is newly added to
      `draftet.config.json` before its first deploy);
    * `:actor` — caller checked with `Authz.can?(actor, :view, table)` for `:extra_table_ids`.
  """
  def schema_snapshot(%Block{} = app_block, %WorkspaceUser{} = app_user, opts \\ []) do
    bindings = bound_tables(app_block)
    extra_ids = Keyword.get(opts, :extra_table_ids, []) |> Enum.uniq()
    actor = Keyword.get(opts, :actor)
    filter_bound_by_actor = Keyword.get(opts, :filter_bound_by_actor, false)
    require_app_access = Keyword.get(opts, :require_app_access, false)
    ids = Enum.uniq(Enum.map(bindings, & &1["tableId"]) ++ extra_ids)

    tables_by_id =
      if ids == [] do
        %{}
      else
        Repo.all(
          from t in Block,
            left_join: owner_app in Block,
            on:
              owner_app.id == t.parent_id and owner_app.workspace_id == t.workspace_id and
                owner_app.type == :app and owner_app.alive == true,
            where:
              t.workspace_id == ^app_block.workspace_id and t.id in ^ids and t.type == :table and
                t.alive == true,
            select: {t, owner_app}
        )
        |> Map.new(fn {t, owner_app} -> {t.id, {t, owner_app}} end)
      end

    Authz.with_cache(fn ->
      tables =
        for %{"alias" => alias_name, "tableId" => table_id} <- bindings,
            reduce: [] do
          acc ->
            case tables_by_id[table_id] do
              {table, owner_app} ->
                if filter_bound_by_actor and not is_nil(actor) and
                     not Authz.can?(actor, :view, table) do
                  acc
                else
                  [describe_bound_table(alias_name, table, owner_app, app_block, app_user) | acc]
                end

              nil ->
                if filter_bound_by_actor do
                  acc
                else
                  [
                    %{
                      alias: alias_name,
                      tableId: table_id,
                      name: "(Deleted table)",
                      owned: false,
                      ownerKind: "workspace",
                      ownerAppId: nil,
                      hasReadAccess: false,
                      hasWriteAccess: false,
                      schemaHash: nil,
                      fields: [],
                      indexes: []
                    }
                    | acc
                  ]
                end
            end
        end
        |> Enum.reverse()

      extra_tables =
        if extra_ids == [] do
          %{}
        else
          for table_id <- extra_ids,
              {table, owner_app} <- [tables_by_id[table_id]],
              not is_nil(table),
              is_nil(actor) or Authz.can?(actor, :view, table),
              not require_app_access or Authz.can?(app_user, :view, table),
              into: %{} do
            {table_id, describe_bound_table(nil, table, owner_app, app_block, app_user)}
          end
        end

      exports =
        case fetch_functions_source(app_block) do
          {:ok, ""} ->
            %{}

          {:ok, source} ->
            case Backend.Functions.analyze(source, workspace_id: app_block.workspace_id) do
              {:ok, map} -> map
              {:error, _} -> %{}
            end

          {:error, reason} ->
            Logger.warning(
              "Failed to load functions blob for schema snapshot of app #{app_block.id}: #{inspect(reason)}"
            )

            %{}
        end

      base = %{
        appId: app_block.id,
        name: app_block.text || "",
        appUserId: app_user.id,
        uiEntries: ui_entry_names(app_block),
        tables: tables,
        functions:
          exports
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {name, info} ->
            %{
              name: name,
              kind: info["kind"] || "query",
              visibility: info["visibility"] || "app"
            }
          end)
      }

      if extra_ids == [], do: base, else: Map.put(base, :extraTables, extra_tables)
    end)
  end

  defp describe_bound_table(alias_name, table, owner_app, app_block, app_user) do
    {_raw, fields} = Tables.sync_fields(table.workspace_id, table.id)
    field_names_by_id = Map.new(fields, &{&1.id, &1.name})
    raw_indexes = RowIndexes.list(table.id)

    indexes =
      Enum.map(raw_indexes, fn idx ->
        public = idx |> RowIndexes.spec() |> RowIndexes.public_spec()

        enriched_fields =
          Enum.map(public.fields, fn %{fieldId: fid} = col ->
            Map.put(col, :fieldName, Map.get(field_names_by_id, fid))
          end)

        public
        |> Map.put(:fields, enriched_fields)
        |> Map.merge(%{id: idx.id, name: idx.name, building: not idx.built})
      end)

    owner_app_id = owner_app && owner_app.id

    %{
      alias: alias_name,
      tableId: table.id,
      name: table.text || "",
      owned: table.parent_id == app_block.id,
      ownerKind: if(owner_app_id, do: "app", else: "workspace"),
      ownerAppId: owner_app_id,
      pagesEnabled: Tables.pages_enabled?(table),
      hasReadAccess: Authz.can?(app_user, :view, table),
      hasWriteAccess: Authz.can?(app_user, :edit_content, table),
      schemaHash: compute_schema_hash(fields, raw_indexes),
      fields:
        Enum.map(fields, fn f ->
          %{
            id: f.id,
            name: f.name,
            type: Atom.to_string(f.type),
            options:
              Enum.map(f.options || [], fn o ->
                %{id: o.id, name: o.name, color: o.color}
              end)
          }
        end),
      indexes: indexes
    }
  end

  @doc "Tables in the workspace that `actor` can share with `app_user`."
  def list_bindable_tables(actor, workspace_id, app_user) do
    rows =
      Repo.all(
        from t in Block,
          left_join: parent in Block,
          on: parent.id == t.parent_id and parent.workspace_id == t.workspace_id,
          where: t.workspace_id == ^workspace_id and t.type == :table and t.alive == true,
          order_by: [asc: t.text, asc: t.id],
          select: {t, parent}
      )

    Authz.with_cache(fn ->
      for {t, parent} <- rows,
          Authz.can?(actor, :view, t) and
            (Authz.can?(actor, :share_resource, t) or
               Authz.can?(actor, :manage_resource_permissions, t) or
               Authz.can?(actor, :edit_content, t)) do
        owned_by_other_app =
          not is_nil(parent) and parent.type == :app and parent.alive == true

        %{
          tableId: t.id,
          name: t.text || "Untitled table",
          parentName: (parent && parent.text) || "",
          parentId: t.parent_id,
          ownedByOtherApp: owned_by_other_app,
          hasReadAccess: Authz.can?(app_user, :view, t),
          hasAppAccess: Authz.can?(app_user, :edit_content, t),
          canGrantAccess:
            Authz.can?(actor, :share_resource, t) or
              Authz.can?(actor, :manage_resource_permissions, t)
        }
      end
    end)
  end

  @doc """
  Workspace tables that `app_user` already has access to (`:view`), excluding tables owned by
  `app_block` or already declared in `bound_tables(app_block)`. Used on the App page's Tables
  tab so developers can see which shared tables are ready to declare in `schema.ts`.
  """
  def list_shared_unbound_tables(actor, %Block{type: :app} = app_block, %WorkspaceUser{} = app_user) do
    bound_ids = bound_tables(app_block) |> MapSet.new(& &1["tableId"])

    rows =
      Repo.all(
        from t in Block,
          left_join: parent in Block,
          on: parent.id == t.parent_id and parent.workspace_id == t.workspace_id,
          where:
            t.workspace_id == ^app_block.workspace_id and t.type == :table and t.alive == true and
              (is_nil(t.parent_id) or t.parent_id != ^app_block.id),
          order_by: [asc: t.text, asc: t.id],
          select: {t, parent}
      )

    Authz.with_cache(fn ->
      for {t, parent} <- rows,
          not MapSet.member?(bound_ids, t.id),
          Authz.can?(app_user, :view, t) and Authz.can?(actor, :view, t) do
        owned_by_other_app =
          not is_nil(parent) and parent.type == :app and parent.alive == true

        %{
          tableId: t.id,
          name: t.text || "Untitled table",
          parentName: (parent && parent.text) || "",
          ownerKind: if(owned_by_other_app, do: "app", else: "workspace"),
          hasReadAccess: true,
          hasWriteAccess: Authz.can?(app_user, :edit_content, t)
        }
      end
    end)
  end

  ## Owned Tables & Access Grants

  @doc """
  Creates a new table owned directly by `app_block` (with a default view inside the table),
  optionally creates fields & named indexes, and binds it to `app_block` under `alias_name`.
  """
  def create_owned_table!(actor, %Block{type: :app} = app_block, alias_name, opts \\ []) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)
    table_name = Keyword.get(opts, :name, alias_name)
    pages_enabled = Keyword.get(opts, :pages_enabled, true)

    unless is_boolean(pages_enabled),
      do: raise(ArgumentError, "pagesEnabled must be a boolean")

    table_id = Ecto.UUID.generate()
    view_id = Ecto.UUID.generate()
    workspace_id = app_block.workspace_id
    text_state = Base.encode64(TextCrdt.put_plain_text(table_name).text_state)

    ops = [
      %{
        "command" => "set",
        "pointer" => %{
          "table" => "block",
          "id" => table_id,
          "workspaceId" => workspace_id
        },
        "path" => [],
        "args" => %{
          "id" => table_id,
          "type" => "table",
          "workspace_id" => workspace_id,
          "space_id" => app_block.space_id,
          "alive" => true,
          "children" => [],
          "properties" => %{"pagesEnabled" => pages_enabled},
          "textState" => text_state
        }
      },
      %{
        "command" => "setParent",
        "pointer" => %{"table" => "block", "id" => table_id, "workspaceId" => workspace_id},
        "path" => [],
        "args" => %{"parentId" => app_block.id}
      },
      %{
        "command" => "listAfter",
        "pointer" => %{"table" => "block", "id" => app_block.id, "workspaceId" => workspace_id},
        "path" => ["children"],
        "args" => %{"id" => table_id}
      },
      %{
        "command" => "set",
        "pointer" => %{
          "table" => "block",
          "id" => view_id,
          "workspaceId" => workspace_id
        },
        "path" => [],
        "args" => %{
          "id" => view_id,
          "type" => "table_view",
          "workspace_id" => workspace_id,
          "space_id" => app_block.space_id,
          "alive" => true,
          "children" => [],
          "properties" => %{
            "tableBlockId" => table_id,
            "viewType" => "grid",
            "fieldOrder" => [],
            "fieldVisibility" => %{},
            "filter" => %{},
            "sort" => []
          },
          "textState" => text_state
        }
      },
      %{
        "command" => "setParent",
        "pointer" => %{"table" => "block", "id" => view_id, "workspaceId" => workspace_id},
        "path" => [],
        "args" => %{"parentId" => table_id}
      },
      %{
        "command" => "listAfter",
        "pointer" => %{"table" => "block", "id" => table_id, "workspaceId" => workspace_id},
        "path" => ["children"],
        "args" => %{"id" => view_id}
      }
    ]

    case PageWrites.submit(actor, workspace_id, ops, "apps") do
      {:ok, _} -> :ok
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end

    ensure_table_fields!(actor, app_block.workspace_id, table_id, Keyword.get(opts, :fields, []))
    ensure_table_indexes!(app_block.workspace_id, table_id, Keyword.get(opts, :indexes, %{}))

    if Keyword.get(opts, :bind, true) do
      bind_table!(actor, Repo.get!(Block, app_block.id), alias_name, table_id)
    end

    Repo.get!(Block, table_id)
  end

  def bind_table!(actor, %Block{type: :app} = app_block, alias_name, table_id) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)
    existing = bound_tables(app_block)

    updated =
      existing
      |> Enum.reject(&(&1["alias"] == alias_name or &1["tableId"] == table_id))
      |> Kernel.++([%{"alias" => alias_name, "tableId" => table_id}])

    update_app_properties!(actor, app_block, %{"tables" => updated})
  end

  def unbind_table!(actor, %Block{type: :app} = app_block, alias_name) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)
    updated = Enum.reject(bound_tables(app_block), &(&1["alias"] == alias_name))
    update_app_properties!(actor, app_block, %{"tables" => updated})
  end

  @doc """
  Grants `app_user` read or edit access directly on a workspace table.
  `opts[:access]` may be `"read"` or `"write"` (default `"write"`). Tables owned by another
  app are always granted read-only access.
  """
  def grant_table_access!(actor, %Block{type: :app} = app_block, table_id, opts \\ []) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)
    {_block, app_user} = get_app_with_user!(app_block.workspace_id, app_block.id)

    table =
      Repo.get_by!(Block,
        id: table_id,
        workspace_id: app_block.workspace_id,
        type: :table,
        alive: true
      )

    workspace = Workspaces.get_workspace!(app_block.workspace_id)
    roles = Permissions.list_delegable_roles(actor, table)
    owner_app_id = owning_app_id(app_block.workspace_id, table.id)
    owned_by_other_app? = not is_nil(owner_app_id) and owner_app_id != app_block.id
    requested_access = Keyword.get(opts, :access, "write")
    read_only? = owned_by_other_app? or requested_access == "read"

    role =
      if read_only? do
        Enum.find(roles, fn r ->
          Backend.Permissions.Capabilities.includes?(r.capability_mask, :view) and
            not Backend.Permissions.Capabilities.includes?(r.capability_mask, :edit_content)
        end) ||
          raise ArgumentError,
                "Cannot grant read-only access (no read-only role available)"
      else
        Enum.find(roles, fn r ->
          Backend.Permissions.Capabilities.includes?(r.capability_mask, :edit_content)
        end) || List.first(roles) ||
          raise ArgumentError, "No delegable role available to grant access"
      end

    case Permissions.create_binding(actor, workspace, %{
           principal_type: "user",
           principal_id: app_user.id,
           role_id: role.id,
           scope_type: "resource",
           scope_id: table.id,
           applies_to_children: true
         }) do
      {:ok, _binding} -> :ok
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, %Ecto.Changeset{} = cs} -> {:error, cs}
      {:error, reason} -> {:error, reason}
    end
  end

  ## Deployments & Rollback

  @doc """
  Atomically deploys functions, named UI bundles, and declarative table/field/index specs.

  Single-owner schema & server-side activation rules:
    * App-owned tables (`owned: true`) are reconciled in two phases:
        1. Expand (safe for live traffic): creates missing tables, adds missing fields/options,
           and starts any new indexes.
        2. Activate & contract: once all required (non-staged) indexes have `built = true`,
           switches `functions`/`ui`/`tables` live and drops removed fields/options/indexes.
      If a new non-staged index is added to a table with existing rows, the deployment is saved
      with `status: "pending"` and completed durably in the background by
      `Backend.Workflows.ActivateAppDeployment` while the previous version keeps serving traffic.
    * Destructive changes (removing a field/option or changing a field's type while live rows
      still have data in it) are rejected unless `allowDestructive: true` is passed.
    * External tables (`tableId`) are strictly schema-read-only: declaring `fields` or `indexes`
      on them is rejected, and if `schemaHash` is provided it must match the live table's schema
      hash both at deploy time and again right before pending activation.
  """
  def deploy!(actor, %Block{type: :app} = app_block, params) when is_map(params) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    allow_destructive = params["allowDestructive"] == true

    defer_index_builds =
      Application.get_env(:backend, :endurant_enabled, true) or
        (Application.get_env(:backend, :allow_deferred_index_builds_without_endurant, false) and
           params["deferIndexBuilds"] == true)

    # Validate, analyze, and upload any newly provided bundles BEFORE acquiring the DB
    # transaction / advisory lock so storage I/O never holds pooled DB connections.
    uploaded_functions =
      case Map.fetch(params, "functions") do
        {:ok, src} when is_binary(src) ->
          validate_functions_bundle!(src)

          exports =
            case if(src == "",
                   do: {:ok, %{}},
                   else: Backend.Functions.analyze(src, workspace_id: app_block.workspace_id)
                 ) do
              {:ok, map} -> map
              {:error, message} -> raise ArgumentError, message
            end

          {fn_hash, fn_bytes} = Blobs.put_blob!(app_block.workspace_id, src)
          {:provided, fn_hash, fn_bytes, exports}

        :error ->
          :carry_forward

        _ ->
          raise ArgumentError, "functions must be a string"
      end

    uploaded_ui =
      case Map.fetch(params, "ui") do
        {:ok, ui} when is_map(ui) ->
          validate_ui_bundles!(ui)
          {ui_hashes, ui_bytes} = Blobs.put_ui_entries!(app_block.workspace_id, ui)
          {:provided, ui_hashes, ui_bytes}

        :error ->
          :carry_forward

        _ ->
          raise ArgumentError, "ui must be an object of entry => html"
      end

    {:ok, {result, prunable_hashes}} =
      Backend.Events.transaction(fn ->
        lock_app!(app_block.id)

        app_block = Repo.get!(Block, app_block.id)
        {_b, app_user} = get_app_with_user!(app_block.workspace_id, app_block.id)
        current_tables = bound_tables(app_block)
        latest_active = latest_active_deployment(app_block.id)

        {fn_hash, fn_bytes, exports} =
          case uploaded_functions do
            {:provided, h, b, e} ->
              {h, b, e}

            :carry_forward ->
              carry_forward_functions!(app_block, latest_active)
          end

        {ui_hashes, ui_bytes} =
          case uploaded_ui do
            {:provided, h, b} ->
              {h, b}

            :carry_forward ->
              carry_forward_ui!(app_block, latest_active)
          end

        %{
          tables: next_tables,
          pending_index_ids: pending_index_ids,
          external_hashes: external_hashes,
          owned_cleanups: owned_cleanups,
          has_type_changes: has_type_changes?
        } =
          case Map.fetch(params, "tables") do
            {:ok, decls} when is_list(decls) ->
              expand_table_declarations!(
                actor,
                app_block,
                app_user,
                current_tables,
                decls,
                allow_destructive,
                defer_index_builds
              )

            :error ->
              %{
                tables: current_tables,
                pending_index_ids: [],
                external_hashes: %{},
                owned_cleanups: [],
                has_type_changes: false
              }

            _ ->
              raise ArgumentError, "tables must be a list"
          end

        pending_index_ids = Enum.uniq(pending_index_ids)

        if pending_index_ids != [] and has_type_changes? do
          raise ArgumentError,
                "Cannot change a field's type in the same deployment as a deferred index build on a populated table; apply the type change separately so live traffic is not disrupted"
        end

        if pending_index_ids == [] do
          supersede_pending_deployments!(app_block.id)

          updated_block =
            update_app_properties!(actor, Repo.get!(Block, app_block.id), %{
              "functionsHash" => fn_hash,
              "uiHashes" => ui_hashes,
              "tables" => next_tables
            })

          contract_owned_tables!(
            actor,
            app_block.workspace_id,
            owned_cleanups,
            allow_destructive
          )

          next_version = next_deployment_version(app_block.id)

          deployment =
            %Deployment{}
            |> Deployment.changeset(%{
              workspace_id: app_block.workspace_id,
              app_block_id: app_block.id,
              version: next_version,
              deployed_by: actor.id,
              source: Map.get(params, "source", "cli"),
              note: Map.get(params, "note"),
              functions_blob_hash: fn_hash,
              functions_bytes: fn_bytes,
              ui_blob_hashes: ui_hashes,
              ui_bytes: ui_bytes,
              tables: next_tables,
              exported_functions: exports,
              status: "active",
              activated_at: DateTime.utc_now()
            })
            |> Repo.insert!()

          {_deleted, prunable_hashes} =
            maybe_auto_prune_deployments_tx!(app_block.workspace_id, app_block.id)

          {{:ok, deployment, schema_snapshot(updated_block, app_user)}, prunable_hashes}
        else
          deployment =
            insert_pending_deployment!(
              app_block,
              actor,
              params,
              %{
                functions_blob_hash: fn_hash,
                functions_bytes: fn_bytes,
                ui_blob_hashes: ui_hashes,
                ui_bytes: ui_bytes
              },
              next_tables,
              exports,
              pending_index_ids,
              %{
                "externalHashes" => external_hashes,
                "ownedReconcile" => owned_cleanups,
                "allowDestructive" => allow_destructive
              }
            )

          {{:ok, deployment, schema_snapshot(Repo.get!(Block, app_block.id), app_user)}, []}
        end
      end)

    Blobs.delete_unreferenced_blobs!(app_block.workspace_id, prunable_hashes)
    result
  end

  defp latest_active_deployment(app_block_id) do
    Repo.one(
      from d in Deployment,
        where: d.app_block_id == ^app_block_id and d.status == "active",
        order_by: [desc: d.version],
        limit: 1
    )
  end

  defp carry_forward_functions!(%Block{properties: properties} = app_block, latest_active) do
    case properties["functionsHash"] do
      nil ->
        {nil, 0, %{}}

      "" ->
        {nil, 0, %{}}

      hash when is_binary(hash) ->
        if latest_active && latest_active.functions_blob_hash == hash do
          {hash, latest_active.functions_bytes || 0, latest_active.exported_functions || %{}}
        else
          src = Blobs.fetch_blob!(app_block.workspace_id, hash)

          exports =
            case Backend.Functions.analyze(src, workspace_id: app_block.workspace_id) do
              {:ok, map} -> map
              {:error, message} -> raise ArgumentError, message
            end

          {hash, byte_size(src), exports}
        end
    end
  end

  defp carry_forward_ui!(%Block{workspace_id: workspace_id, properties: properties}, latest_active) do
    hashes = properties["uiHashes"] || %{}

    cond do
      map_size(hashes) == 0 ->
        {%{}, 0}

      latest_active && latest_active.ui_blob_hashes == hashes ->
        {hashes, latest_active.ui_bytes || 0}

      true ->
        {hashes, Blobs.total_byte_size(workspace_id, Map.values(hashes))}
    end
  end

  @doc """
  Durable activation step run by `Backend.Workflows.ActivateAppDeployment`: builds every
  pending index, re-verifies external `schemaHash` contracts, activates the new code/UI/tables,
  and runs deferred cleanup. Safe to retry or call directly in tests.
  """
  def complete_pending_deployment!(deployment_id) do
    case Repo.get(Deployment, deployment_id) do
      %Deployment{status: "pending"} = deployment ->
        do_complete_pending_deployment!(deployment)

      _ ->
        :noop
    end
  end

  defp do_complete_pending_deployment!(%Deployment{} = deployment) do
    # 1. Build every required index (idempotent, batched, safe across restarts).
    build_result =
      Enum.reduce_while(deployment.pending_index_ids || [], :ok, fn index_id, :ok ->
        case Repo.get(Deployment, deployment.id) do
          %Deployment{status: "pending"} ->
            case index_build_state(index_id) do
              :built ->
                {:cont, :ok}

              :building ->
                case RowIndexes.build!(index_id) do
                  :ok -> {:cont, :ok}
                  :dropped -> {:halt, {:failed, "Required index was dropped before activation"}}
                end

              :missing ->
                {:halt, {:failed, "Required index no longer exists"}}
            end

          _ ->
            {:halt, :superseded}
        end
      end)

    case build_result do
      :superseded ->
        :noop

      {:failed, reason} ->
        fail_pending_deployment!(deployment.id, reason)
        :failed

      :ok ->
        activate_ready_deployment!(deployment.id)
    end
  end

  defp activate_ready_deployment!(deployment_id) do
    case Repo.get(Deployment, deployment_id) do
      %Deployment{status: "pending", app_block_id: app_block_id, workspace_id: workspace_id} ->
        {:ok, {outcome, prunable_hashes}} =
          Backend.Events.transaction(fn ->
            lock_app!(app_block_id)

            case Repo.get(Deployment, deployment_id) do
              %Deployment{status: "pending"} = deployment ->
                run_locked_activation!(deployment)

              _ ->
                {:noop, []}
            end
          end)

        Blobs.delete_unreferenced_blobs!(workspace_id, prunable_hashes)
        outcome

      _ ->
        :noop
    end
  end

  defp run_locked_activation!(%Deployment{} = deployment) do
    app_block =
      Repo.get_by(Block,
        id: deployment.app_block_id,
        workspace_id: deployment.workspace_id,
        type: :app,
        alive: true
      )

    actor =
      deployment.deployed_by &&
        Repo.get_by(WorkspaceUser,
          id: deployment.deployed_by,
          workspace_id: deployment.workspace_id,
          status: "active"
        )

    cleanup = deployment.pending_cleanup || %{}
    external_hashes = Map.get(cleanup, "externalHashes", %{})
    owned_cleanups = Map.get(cleanup, "ownedReconcile", [])
    allow_destructive = Map.get(cleanup, "allowDestructive", false) == true

    cond do
      is_nil(app_block) ->
        fail_pending_deployment!(deployment.id, "App no longer exists")
        {:failed, []}

      is_nil(actor) or not can_edit_app?(actor, app_block) ->
        fail_pending_deployment!(
          deployment.id,
          "Deployer no longer has permission to update this app"
        )

        {:failed, []}

      true ->
        {_b, app_user} = get_app_with_user!(app_block.workspace_id, app_block.id)

        with :ok <- verify_external_hashes(app_block.workspace_id, app_user, external_hashes),
             :ok <-
               revalidate_owned_cleanups(
                 app_block.workspace_id,
                 owned_cleanups,
                 allow_destructive
               ) do
          update_app_properties!(actor, app_block, %{
            "functionsHash" => deployment.functions_blob_hash,
            "uiHashes" => deployment.ui_blob_hashes || %{},
            "tables" => deployment.tables
          })

          contract_owned_tables!(actor, app_block.workspace_id, owned_cleanups, allow_destructive)

          {updated_count, _} =
            Repo.update_all(
              from(d in Deployment,
                where: d.id == ^deployment.id and d.status == "pending"
              ),
              set: [
                status: "active",
                activated_at: DateTime.utc_now(),
                pending_index_ids: [],
                pending_cleanup: %{},
                updated_at: DateTime.utc_now()
              ]
            )

          if updated_count == 1 do
            {_deleted, prunable_hashes} =
              maybe_auto_prune_deployments_tx!(app_block.workspace_id, app_block.id)

            {:ok, prunable_hashes}
          else
            {:noop, []}
          end
        else
          {:error, reason} ->
            fail_pending_deployment!(deployment.id, reason)
            {:failed, []}
        end
    end
  end

  defp revalidate_owned_cleanups(_workspace_id, _cleanups, true), do: :ok

  defp revalidate_owned_cleanups(workspace_id, cleanups, false) when is_list(cleanups) do
    Enum.reduce_while(cleanups, :ok, fn %{"tableId" => table_id} = item, :ok ->
      field_specs = Map.get(item, "fields", [])
      pages_enabled = Map.get(item, "pagesEnabled")

      try do
        validate_owned_table_reconciliation!(
          workspace_id,
          table_id,
          field_specs,
          false,
          pages_enabled
        )

        {:cont, :ok}
      rescue
        e in ArgumentError -> {:halt, {:error, Exception.message(e)}}
      end
    end)
  end

  defp revalidate_owned_cleanups(_workspace_id, _cleanups, _allow_destructive), do: :ok

  defp verify_external_hashes(workspace_id, app_user, hashes) when is_map(hashes) do
    Enum.reduce_while(hashes, :ok, fn {table_id, expected}, :ok ->
      table =
        Repo.get_by(Block,
          id: table_id,
          workspace_id: workspace_id,
          type: :table,
          alive: true
        )

      cond do
        is_nil(table) ->
          {:halt, {:error, "External table #{table_id} was deleted while indexes were building"}}

        not Authz.can?(app_user, :view, table) ->
          {:halt,
           {:error,
            "App lost access to external table #{table_id} while indexes were building; re-share the table and re-run deploy"}}

        table_schema_hash(workspace_id, table_id) != expected ->
          {:halt,
           {:error,
            "External table #{table_id} schema changed while indexes were building; re-run deploy to re-verify"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp verify_external_hashes(_workspace_id, _app_user, _hashes), do: :ok

  defp index_build_state(index_id) do
    case Repo.query!("SELECT built FROM table_row_indexes WHERE id = $1", [
           Ecto.UUID.dump!(index_id)
         ]).rows do
      [[true]] -> :built
      [[false]] -> :building
      [] -> :missing
    end
  end

  defp table_has_live_rows?(table_id) do
    %{rows: [[exists]]} =
      Repo.query!(
        """
        SELECT EXISTS (
          SELECT 1
          FROM table_rows r
          JOIN blocks b ON b.id = r.id
          WHERE r.table_id = $1 AND b.alive = true
        )
        """,
        [Ecto.UUID.dump!(table_id)]
      )

    exists == true
  end

  defp lock_app!(app_block_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [app_block_id])
  end

  defp next_deployment_version(app_block_id) do
    (Repo.one(
       from d in Deployment,
         where: d.app_block_id == ^app_block_id,
         select: max(d.version)
     ) || 0) + 1
  end

  defp supersede_pending_deployments!(app_block_id) do
    pending_ids =
      Repo.all(
        from d in Deployment,
          where: d.app_block_id == ^app_block_id and d.status == "pending",
          select: d.pending_index_ids
      )
      |> List.flatten()
      |> Enum.uniq()

    Repo.update_all(
      from(d in Deployment, where: d.app_block_id == ^app_block_id and d.status == "pending"),
      set: [status: "superseded", updated_at: DateTime.utc_now()]
    )

    drop_orphaned_unbuilt_indexes!(app_block_id, pending_ids)
  end

  @doc false
  def fail_pending_deployment!(deployment_id, reason) do
    case Repo.get(Deployment, deployment_id) do
      %Deployment{status: "pending", app_block_id: app_block_id, pending_index_ids: index_ids} ->
        Repo.update_all(
          from(d in Deployment, where: d.id == ^deployment_id and d.status == "pending"),
          set: [status: "failed", error: reason, updated_at: DateTime.utc_now()]
        )

        drop_orphaned_unbuilt_indexes!(app_block_id, index_ids || [])

      _ ->
        :ok
    end
  end

  defp drop_orphaned_unbuilt_indexes!(_app_block_id, []), do: :ok

  defp drop_orphaned_unbuilt_indexes!(app_block_id, candidate_ids) do
    still_needed =
      Repo.all(
        from d in Deployment,
          where: d.app_block_id == ^app_block_id and d.status == "pending",
          select: d.pending_index_ids
      )
      |> List.flatten()
      |> MapSet.new()

    for index_id <- Enum.uniq(candidate_ids),
        not MapSet.member?(still_needed, index_id) do
      case Repo.query!(
             "SELECT table_id, name FROM table_row_indexes WHERE id = $1 AND built = false",
             [Ecto.UUID.dump!(index_id)]
           ).rows do
        [[table_bin, name]] ->
          RowIndexes.drop!(Ecto.UUID.load!(table_bin), name)

        _ ->
          :ok
      end
    end

    :ok
  end

  def get_deployment(app_block_id, deployment_id) do
    case Ecto.UUID.cast(deployment_id) do
      {:ok, _} ->
        Repo.get_by(Deployment, id: deployment_id, app_block_id: app_block_id)

      :error ->
        nil
    end
  end

  defp insert_pending_deployment!(
         app_block,
         actor,
         params,
         blob_meta,
         next_tables,
         exports,
         pending_index_ids,
         pending_cleanup
       ) do
    multi =
      Ecto.Multi.new()
      |> Ecto.Multi.run(:supersede, fn _repo, _changes ->
        supersede_pending_deployments!(app_block.id)
        {:ok, :ok}
      end)
      |> Ecto.Multi.run(:deployment, fn _repo, _changes ->
        version = next_deployment_version(app_block.id)

        %Deployment{}
        |> Deployment.changeset(%{
          workspace_id: app_block.workspace_id,
          app_block_id: app_block.id,
          version: version,
          deployed_by: actor.id,
          source: Map.get(params, "source", "cli"),
          note: Map.get(params, "note"),
          functions_blob_hash: blob_meta.functions_blob_hash,
          functions_bytes: blob_meta.functions_bytes,
          ui_blob_hashes: blob_meta.ui_blob_hashes,
          ui_bytes: blob_meta.ui_bytes,
          tables: next_tables,
          exported_functions: exports,
          status: "pending",
          pending_index_ids: pending_index_ids,
          pending_cleanup: pending_cleanup
        })
        |> Repo.insert()
      end)

    multi =
      if Application.get_env(:backend, :endurant_enabled, true) do
        Endurant.insert(
          multi,
          :activate,
          Backend.Workflows.ActivateAppDeployment,
          fn %{deployment: d} -> %{"deployment_id" => d.id} end
        )
      else
        multi
      end

    {:ok, %{deployment: deployment}} = Repo.transaction(multi)
    deployment
  end

  def rollback!(actor, %Block{type: :app} = app_block, deployment_id) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    target =
      Repo.get_by!(Deployment,
        id: deployment_id,
        app_block_id: app_block.id,
        workspace_id: app_block.workspace_id
      )

    if target.status != "active" do
      raise ArgumentError, "Can only roll back to an active deployment"
    end

    # Verify every referenced blob is still readable in storage before activating rollback.
    Blobs.verify_deployment_blobs!(target)

    {:ok, {result, prunable_hashes}} =
      Backend.Events.transaction(fn ->
        lock_app!(app_block.id)

        app_block = Repo.get!(Block, app_block.id)
        {_b, app_user} = get_app_with_user!(app_block.workspace_id, app_block.id)
        current_tables = bound_tables(app_block)

        %{tables: next_tables} =
          expand_table_declarations!(
            actor,
            app_block,
            app_user,
            current_tables,
            target.tables || [],
            false,
            false
          )

        supersede_pending_deployments!(app_block.id)

        updated_block =
          update_app_properties!(actor, Repo.get!(Block, app_block.id), %{
            "functionsHash" => target.functions_blob_hash,
            "uiHashes" => target.ui_blob_hashes || %{},
            "tables" => next_tables
          })

        next_version = next_deployment_version(app_block.id)

        deployment =
          %Deployment{}
          |> Deployment.changeset(%{
            workspace_id: app_block.workspace_id,
            app_block_id: app_block.id,
            version: next_version,
            deployed_by: actor.id,
            source: "rollback",
            note: "Rolled back to v#{target.version}",
            functions_blob_hash: target.functions_blob_hash,
            functions_bytes: target.functions_bytes || 0,
            ui_blob_hashes: target.ui_blob_hashes || %{},
            ui_bytes: target.ui_bytes || 0,
            tables: next_tables,
            exported_functions: target.exported_functions || %{},
            status: "active",
            activated_at: DateTime.utc_now()
          })
          |> Repo.insert!()

        {_deleted, prunable_hashes} =
          maybe_auto_prune_deployments_tx!(app_block.workspace_id, app_block.id)

        {{:ok, deployment, schema_snapshot(updated_block, app_user)}, prunable_hashes}
      end)

    Blobs.delete_unreferenced_blobs!(app_block.workspace_id, prunable_hashes)
    result
  end

  @doc """
  Deletes a historical deployment snapshot. Refuses to delete the currently live (latest active)
  deployment or a pending deployment. Requires `can_edit_app?/2`.
  """
  def delete_deployment!(actor, %Block{type: :app} = app_block, deployment_id) do
    unless can_edit_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    {:ok, candidate_hashes} =
      Repo.transaction(fn ->
        lock_app!(app_block.id)

        target =
          Repo.get_by!(Deployment,
            id: deployment_id,
            app_block_id: app_block.id,
            workspace_id: app_block.workspace_id
          )

        if target.status == "pending" do
          raise ArgumentError, "Cannot delete a pending deployment"
        end

        latest_active_id =
          Repo.one(
            from d in Deployment,
              where: d.app_block_id == ^app_block.id and d.status == "active",
              order_by: [desc: d.version],
              limit: 1,
              select: d.id
          )

        if target.id == latest_active_id do
          raise ArgumentError, "Cannot delete the currently active deployment"
        end

        hashes = Blobs.deployment_hashes(target)
        Repo.delete!(target)
        hashes
      end)

    Blobs.delete_unreferenced_blobs!(app_block.workspace_id, candidate_hashes)
    :ok
  end

  @doc """
  Deletes older deployments for `app_block_id` beyond the newest `keep_count` deployments.
  Always preserves the latest active deployment and any pending deployments.
  """
  def prune_deployments!(app_block_id, keep_count)
      when is_binary(app_block_id) and is_integer(keep_count) and keep_count >= 1 do
    {:ok, {deleted, workspace_id, candidate_hashes}} =
      Repo.transaction(fn ->
        lock_app!(app_block_id)

        workspace_id =
          Repo.one(from b in Block, where: b.id == ^app_block_id, select: b.workspace_id)

        {deleted, hashes} = prune_deployments_tx!(app_block_id, keep_count)
        {deleted, workspace_id, hashes}
      end)

    if is_binary(workspace_id) do
      Blobs.delete_unreferenced_blobs!(workspace_id, candidate_hashes)
    end

    deleted
  end

  def prune_deployments!(_app_block_id, _keep_count), do: 0

  defp prune_deployments_tx!(app_block_id, keep_count) do
    keep_recent_ids =
      Repo.all(
        from d in Deployment,
          where: d.app_block_id == ^app_block_id,
          order_by: [desc: d.version],
          limit: ^keep_count,
          select: d.id
      )

    latest_active_id =
      Repo.one(
        from d in Deployment,
          where: d.app_block_id == ^app_block_id and d.status == "active",
          order_by: [desc: d.version],
          limit: 1,
          select: d.id
      )

    keep_ids =
      [latest_active_id | keep_recent_ids]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    prunable_query =
      from(d in Deployment,
        where:
          d.app_block_id == ^app_block_id and
            d.status != "pending" and
            d.id not in ^keep_ids
      )

    candidate_hashes =
      prunable_query
      |> Repo.all()
      |> Enum.flat_map(&Blobs.deployment_hashes/1)
      |> Enum.uniq()

    {deleted, _} = Repo.delete_all(prunable_query)
    {deleted, candidate_hashes}
  end

  defp maybe_auto_prune_deployments_tx!(workspace_id, app_block_id) do
    case Repo.one(
           from a in App,
             where: a.workspace_id == ^workspace_id and a.block_id == ^app_block_id,
             select: a.deployment_retention_count
         ) do
      keep when is_integer(keep) and keep >= 1 ->
        prune_deployments_tx!(app_block_id, keep)

      _ ->
        {0, []}
    end
  end

  def list_deployments(app_block_id, limit \\ 20) do
    Repo.all(
      from d in Deployment,
        left_join: u in WorkspaceUser,
        on: u.id == d.deployed_by,
        where: d.app_block_id == ^app_block_id,
        order_by: [desc: d.version],
        limit: ^limit,
        select: {d, u}
    )
    |> Enum.map(fn {d, u} ->
      %{
        id: d.id,
        version: d.version,
        source: d.source,
        note: d.note,
        status: d.status,
        error: d.error,
        pendingIndexCount: length(d.pending_index_ids || []),
        activatedAt: d.activated_at,
        deployedBy: u && %{id: u.id, name: u.name},
        uiEntries: deployment_ui_entries(d),
        functionCount: map_size(d.exported_functions || %{}),
        byteSize: deployment_byte_size(d),
        insertedAt: d.inserted_at
      }
    end)
  end

  defp deployment_ui_entries(%Deployment{ui_blob_hashes: hashes}) do
    if is_map(hashes) and map_size(hashes) > 0, do: hashes |> Map.keys() |> Enum.sort(), else: []
  end

  defp deployment_byte_size(%Deployment{} = d) do
    (d.functions_bytes || 0) +
      (d.ui_bytes || 0) +
      encoded_size(d.tables) +
      encoded_size(d.exported_functions) +
      128
  end

  defp encoded_size(nil), do: 0

  defp encoded_size(term) do
    case Jason.encode(term) do
      {:ok, json} -> byte_size(json)
      _ -> 0
    end
  end

  defp expand_table_declarations!(
         actor,
         app_block,
         app_user,
         current_tables,
         decls,
         allow_destructive,
         defer_index_builds
       ) do
    by_alias = Map.new(current_tables, &{&1["alias"], &1["tableId"]})

    # First pass: validate every declaration (permissions, external schemaHash, duplicate field
    # names, and destructive owned checks) before mutating any table.
    Enum.each(decls, fn decl ->
      alias_name = Map.get(decl, "alias")

      unless is_binary(alias_name) and alias_name != "",
        do: raise(ArgumentError, "each table declaration requires an alias")

      cond do
        is_binary(decl["tableId"]) and decl["tableId"] != "" ->
          validate_external_table_declaration!(actor, app_block, app_user, alias_name, decl)

        decl["owned"] == true ->
          decl_fields = Map.get(decl, "fields", [])
          decl_pages_enabled = validate_pages_enabled_decl!(alias_name, decl)
          validate_declared_fields!(alias_name, decl_fields)

          case existing_owned_table_id(app_block.workspace_id, app_block.id, by_alias[alias_name]) do
            nil ->
              :ok

            table_id ->
              validate_owned_table_reconciliation!(
                app_block.workspace_id,
                table_id,
                decl_fields,
                allow_destructive,
                decl_pages_enabled
              )
          end

        true ->
          raise ArgumentError,
                "table #{inspect(alias_name)} must specify either tableId or owned: true"
      end
    end)

    # Pass 2a: ensure every declared table has a concrete tableId first so same-schema
    # `relation` fields using `targetTableAlias` can resolve to any table in the deploy
    # (including forward references and self-relations).
    {resolved_entries_rev, alias_to_table_id} =
      Enum.reduce(decls, {[], %{}}, fn decl, {entries_acc, map_acc} ->
        alias_name = Map.get(decl, "alias")

        cond do
          is_binary(decl["tableId"]) and decl["tableId"] != "" ->
            table_id = decl["tableId"]
            {[{:external, alias_name, table_id, decl} | entries_acc], Map.put(map_acc, alias_name, table_id)}

          decl["owned"] == true ->
            decl_pages_enabled = Map.get(decl, "pagesEnabled")

            case existing_owned_table_id(
                   app_block.workspace_id,
                   app_block.id,
                   by_alias[alias_name]
                 ) do
              existing_id when is_binary(existing_id) ->
                {[{:existing_owned, alias_name, existing_id, decl} | entries_acc],
                 Map.put(map_acc, alias_name, existing_id)}

              nil ->
                table =
                  create_owned_table!(actor, app_block, alias_name,
                    name: Map.get(decl, "name", alias_name),
                    pages_enabled: if(is_boolean(decl_pages_enabled), do: decl_pages_enabled, else: true),
                    fields: [],
                    indexes: %{},
                    bind: false
                  )

                {[{:new_owned, alias_name, table.id, decl} | entries_acc],
                 Map.put(map_acc, alias_name, table.id)}
            end
        end
      end)

    # Pass 2b (Expand): resolve `targetTableAlias` on relation fields, add new fields/options,
    # and start/create new indexes without dropping removed fields/options/indexes yet.
    {tables_rev, pending_ids, external_hashes, cleanups_rev, has_type_changes?} =
      resolved_entries_rev
      |> Enum.reverse()
      |> Enum.reduce({[], [], %{}, [], false}, fn entry,
                                                  {tables_acc, pending_acc, hashes_acc,
                                                   cleanups_acc, type_changed_acc} ->
        case entry do
          {:external, alias_name, table_id, decl} ->
            hashes_acc =
              case decl["schemaHash"] do
                hash when is_binary(hash) and hash != "" -> Map.put(hashes_acc, table_id, hash)
                _ -> hashes_acc
              end

            {[%{"alias" => alias_name, "tableId" => table_id} | tables_acc], pending_acc,
             hashes_acc, cleanups_acc, type_changed_acc}

          {:existing_owned, alias_name, existing_id, decl} ->
            decl_pages_enabled = Map.get(decl, "pagesEnabled")
            decl_fields = resolve_relation_aliases!(alias_name, Map.get(decl, "fields", []), alias_to_table_id)
            decl_indexes = Map.get(decl, "indexes", %{})

            # Re-enabling pages is non-destructive and safe during expand.
            if decl_pages_enabled == true do
              existing_table = Repo.get!(Block, existing_id)

              unless Tables.pages_enabled?(existing_table) do
                Tables.set_pages_enabled!(
                  app_block.workspace_id,
                  actor.id,
                  existing_id,
                  true
                )
              end
            end

            {new_pending, table_type_changed?} =
              expand_owned_table!(
                actor,
                app_block.workspace_id,
                existing_id,
                decl_fields,
                decl_indexes,
                defer_index_builds
              )

            cleanup =
              %{
                "tableId" => existing_id,
                "fields" => decl_fields,
                "indexes" => decl_indexes
              }
              |> then(fn map ->
                if decl_pages_enabled == false,
                  do: Map.put(map, "pagesEnabled", false),
                  else: map
              end)

            {[%{"alias" => alias_name, "tableId" => existing_id} | tables_acc],
             pending_acc ++ new_pending, hashes_acc, [cleanup | cleanups_acc],
             type_changed_acc or table_type_changed?}

          {:new_owned, alias_name, table_id, decl} ->
            decl_fields = resolve_relation_aliases!(alias_name, Map.get(decl, "fields", []), alias_to_table_id)
            decl_indexes = Map.get(decl, "indexes", %{})

            ensure_table_fields!(actor, app_block.workspace_id, table_id, decl_fields)
            ensure_table_indexes!(app_block.workspace_id, table_id, decl_indexes)

            {[%{"alias" => alias_name, "tableId" => table_id} | tables_acc], pending_acc,
             hashes_acc, cleanups_acc, type_changed_acc}
        end
      end)

    %{
      tables: Enum.reverse(tables_rev),
      pending_index_ids: pending_ids,
      external_hashes: external_hashes,
      owned_cleanups: Enum.reverse(cleanups_rev),
      has_type_changes: has_type_changes?
    }
  end

  defp resolve_relation_aliases!(alias_name, field_specs, alias_to_table_id)
       when is_list(field_specs) do
    Enum.map(field_specs, fn
      %{"type" => "relation", "config" => %{"targetTableAlias" => target_alias} = cfg} = spec
      when is_binary(target_alias) ->
        case Map.get(alias_to_table_id, target_alias) do
          target_id when is_binary(target_id) ->
            resolved_cfg =
              cfg
              |> Map.delete("targetTableAlias")
              |> Map.put("targetTableId", target_id)

            Map.put(spec, "config", resolved_cfg)

          nil ->
            raise ArgumentError,
                  "Relation field #{inspect(spec["name"])} on table #{inspect(alias_name)} references unknown table alias #{inspect(target_alias)}"
        end

      other ->
        other
    end)
  end

  defp resolve_relation_aliases!(_alias_name, other, _alias_to_table_id), do: other

  defp validate_declared_fields!(alias_name, field_specs) when is_list(field_specs) do
    Enum.reduce(field_specs, MapSet.new(), fn spec, seen ->
      case spec do
        %{"name" => name} when is_binary(name) and name != "" ->
          key = String.downcase(name)

          if MapSet.member?(seen, key) do
            raise ArgumentError,
                  "Table #{inspect(alias_name)} declares duplicate field #{inspect(name)}"
          end

          MapSet.put(seen, key)

        _ ->
          seen
      end
    end)

    :ok
  end

  defp validate_declared_fields!(_alias_name, _field_specs), do: :ok

  defp existing_owned_table_id(_workspace_id, _app_id, nil), do: nil

  defp existing_owned_table_id(workspace_id, app_id, table_id) do
    case Repo.get_by(Block,
           id: table_id,
           workspace_id: workspace_id,
           type: :table,
           alive: true
         ) do
      %Block{parent_id: ^app_id} ->
        table_id

      _ ->
        nil
    end
  end

  defp validate_pages_enabled_decl!(alias_name, decl) do
    case Map.fetch(decl, "pagesEnabled") do
      :error ->
        nil

      {:ok, nil} ->
        nil

      {:ok, val} when is_boolean(val) ->
        val

      {:ok, _other} ->
        raise ArgumentError, "Table #{inspect(alias_name)} pagesEnabled must be a boolean"
    end
  end

  defp validate_external_table_declaration!(actor, app_block, app_user, alias_name, decl) do
    table_id = decl["tableId"]

    has_fields = is_list(decl["fields"]) and decl["fields"] != []
    has_indexes = is_map(decl["indexes"]) and map_size(decl["indexes"]) > 0
    has_pages_enabled = Map.get(decl, "pagesEnabled") != nil

    if has_fields or has_indexes or has_pages_enabled do
      raise ArgumentError,
            "External table #{inspect(alias_name)} is schema-read-only; fields, indexes, and pagesEnabled must be managed by the table's owner"
    end

    case Ecto.UUID.cast(table_id) do
      {:ok, _} ->
        table =
          Repo.get_by(Block,
            id: table_id,
            workspace_id: app_block.workspace_id,
            type: :table,
            alive: true
          )

        cond do
          is_nil(table) ->
            raise ArgumentError,
                  "External table #{inspect(alias_name)} (#{table_id}) does not exist"

          not Authz.can?(actor, :view, table) ->
            raise BackendWeb.ForbiddenError

          not Authz.can?(app_user, :view, table) ->
            raise ArgumentError,
                  "External table #{inspect(alias_name)} (#{table_id}) has not been shared with app #{inspect(app_name(app_block))}. Share the table with the app (in the table's Share menu or on the app's Tables tab) before deploying."

          true ->
            :ok
        end

      :error ->
        raise ArgumentError, "External table #{inspect(alias_name)} has an invalid tableId"
    end

    case decl["schemaHash"] do
      expected when is_binary(expected) and expected != "" ->
        live = table_schema_hash(app_block.workspace_id, table_id)

        if live != expected do
          raise SchemaConflictError,
                "External table #{inspect(alias_name)} schema changed since typecheck (expected #{expected}, live #{live}); re-run deploy to refresh types and re-verify"
        end

      _ ->
        :ok
    end
  end

  defp validate_owned_table_reconciliation!(
         _workspace_id,
         _table_id,
         _field_specs,
         true,
         _pages_enabled
       ),
       do: :ok

  defp validate_owned_table_reconciliation!(
         workspace_id,
         table_id,
         field_specs,
         false,
         pages_enabled
       )
       when is_list(field_specs) do
    if pages_enabled == false do
      table = Repo.get!(Block, table_id)

      if Tables.pages_enabled?(table) do
        stats = Tables.row_page_stats(workspace_id, table_id)

        if stats.pagesWithContentCount > 0 do
          raise ArgumentError,
                "Cannot disable pages on table #{inspect(table.text || table_id)} while #{stats.pagesWithContentCount} row page(s) still have content. Clear those pages first, or deploy with --allow-destructive."
        end
      end
    end
    existing =
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true
      )

    declared_by_name =
      for spec <- field_specs,
          is_map(spec),
          is_binary(spec["name"]),
          spec["name"] != "",
          spec["type"] != "title",
          into: %{} do
        {String.downcase(spec["name"]), spec}
      end

    for field <- existing, field.type not in @protected_field_types do
      key = String.downcase(field.name)

      case Map.get(declared_by_name, key) do
        nil ->
          count = field_data_count(table_id, field.id)

          if count > 0 do
            raise ArgumentError,
                  "Cannot remove field #{inspect(field.name)} while #{count} row(s) still have data in it. Clear or migrate those rows first, or deploy with --allow-destructive."
          end

        spec ->
          desired_type = spec["type"]

          if is_binary(desired_type) and desired_type != Atom.to_string(field.type) do
            count = field_data_count(table_id, field.id)

            if count > 0 do
              raise ArgumentError,
                    "Cannot change field #{inspect(field.name)} type from #{field.type} to #{desired_type} while #{count} row(s) have data. Use an expand-backfill-contract migration, or deploy with --allow-destructive."
            end
          else
            if field.type in [:select, :multi_select, :status] and is_list(spec["options"]) do
              validate_removed_options!(table_id, field, spec["options"])
            end
          end
      end
    end

    :ok
  end

  defp validate_removed_options!(table_id, field, desired_options) do
    desired_names =
      desired_options
      |> Enum.map(fn
        name when is_binary(name) -> String.downcase(name)
        %{"name" => name} when is_binary(name) -> String.downcase(name)
        _ -> nil
      end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    existing_options =
      Repo.all(
        from o in Backend.Tables.FieldOption,
          where: o.field_id == ^field.id and o.alive == true
      )

    for opt <- existing_options, not MapSet.member?(desired_names, String.downcase(opt.name)) do
      count = option_usage_count(table_id, field, opt.id)

      if count > 0 do
        raise ArgumentError,
              "Cannot remove option #{inspect(opt.name)} from field #{inspect(field.name)} while #{count} row(s) still use it. Migrate those rows first, or deploy with --allow-destructive."
      end
    end

    :ok
  end

  # Expand phase: safe while old functions are still live. Adds new fields/options, replaces
  # fields whose type changed (already validated empty or allowDestructive), and creates/starts
  # new indexes without dropping removed fields, options, or indexes yet.
  # Returns the list of non-staged index IDs that are still `built == false`.
  defp expand_owned_table!(
         actor,
         workspace_id,
         table_id,
         field_specs,
         indexes,
         defer_index_builds
       ) do
    existing =
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true
      )

    by_name = Map.new(existing, &{String.downcase(&1.name), &1})

    declared_specs =
      for spec <- field_specs,
          is_map(spec),
          is_binary(spec["name"]),
          spec["name"] != "",
          is_binary(spec["type"]),
          spec["type"] != "title",
          do: spec

    type_changed? =
      Enum.reduce(Enum.with_index(declared_specs), false, fn {spec, idx}, changed_acc ->
        name = spec["name"]
        type = spec["type"]

        {field, did_change?} =
          case Map.get(by_name, String.downcase(name)) do
            %Field{} = found ->
              if Atom.to_string(found.type) == type do
                {found, false}
              else
                RowIndexes.drop_with_fields!(table_id, [found.id])
                Tables.delete_field!(workspace_id, actor.id, found.id, %{"tableId" => table_id})

                {create_declared_field!(
                   actor,
                   workspace_id,
                   table_id,
                   spec,
                   length(existing) + idx + 1
                 ), true}
              end

            nil ->
              {create_declared_field!(
                 actor,
                 workspace_id,
                 table_id,
                 spec,
                 length(existing) + idx + 1
               ), false}
          end

        if field.type in [:select, :multi_select, :status] and is_list(spec["options"]) do
          ensure_field_options!(actor, workspace_id, table_id, field, spec["options"])
        end

        changed_acc or did_change?
      end)

    pending =
      expand_table_indexes!(
        workspace_id,
        table_id,
        if(is_map(indexes), do: indexes, else: %{}),
        defer_index_builds
      )

    {pending, type_changed?}
  end

  # Contract phase: runs strictly AFTER the new functions are active. Drops removed fields,
  # removed options, and removed named indexes.
  defp contract_owned_tables!(_actor, _workspace_id, [], _allow_destructive), do: :ok

  defp contract_owned_tables!(actor, workspace_id, cleanups, allow_destructive)
       when is_list(cleanups) do
    for %{"tableId" => table_id} = item <- cleanups do
      field_specs = Map.get(item, "fields", [])
      indexes = Map.get(item, "indexes", %{})
      pages_enabled = Map.get(item, "pagesEnabled")

      unless allow_destructive do
        validate_owned_table_reconciliation!(
          workspace_id,
          table_id,
          field_specs,
          false,
          pages_enabled
        )
      end

      contract_owned_table!(actor, workspace_id, table_id, field_specs, indexes, pages_enabled)
    end

    :ok
  end

  defp contract_owned_table!(actor, workspace_id, table_id, field_specs, indexes, pages_enabled) do
    existing =
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true
      )

    declared_specs =
      for spec <- field_specs,
          is_map(spec),
          is_binary(spec["name"]),
          spec["name"] != "",
          is_binary(spec["type"]),
          spec["type"] != "title",
          do: spec

    declared_by_name = Map.new(declared_specs, &{String.downcase(&1["name"]), &1})

    # Drop removed fields and removed options.
    for field <- existing, field.type not in @protected_field_types do
      case Map.get(declared_by_name, String.downcase(field.name)) do
        nil ->
          RowIndexes.drop_with_fields!(table_id, [field.id])
          Tables.delete_field!(workspace_id, actor.id, field.id, %{"tableId" => table_id})

        spec ->
          if field.type in [:select, :multi_select, :status] and is_list(spec["options"]) do
            drop_removed_field_options!(actor, workspace_id, table_id, field, spec["options"])
          end
      end
    end

    # Drop removed indexes.
    desired_names =
      if is_map(indexes), do: MapSet.new(Map.keys(indexes)), else: MapSet.new()

    for idx <- RowIndexes.list(table_id), not MapSet.member?(desired_names, idx.name) do
      RowIndexes.drop!(table_id, idx.name)
    end

    if pages_enabled == false do
      table = Repo.get!(Block, table_id)

      if Tables.pages_enabled?(table) do
        Tables.set_pages_enabled!(workspace_id, actor.id, table_id, false)
      end
    end

    :ok
  end

  defp create_declared_field!(actor, workspace_id, table_id, spec, rank_index) do
    field_id = Ecto.UUID.generate()
    rank = "b#{String.pad_leading(Integer.to_string(rank_index), 6, "0")}"

    Tables.create_field!(workspace_id, actor.id, field_id, %{
      "tableId" => table_id,
      "name" => spec["name"],
      "type" => spec["type"],
      "rank" => rank,
      "config" => Map.get(spec, "config", %{})
    })

    Repo.get!(Field, field_id)
  end

  defp drop_removed_field_options!(actor, workspace_id, table_id, field, options) do
    desired_names =
      options
      |> Enum.map(fn
        name when is_binary(name) -> String.downcase(name)
        %{"name" => name} when is_binary(name) -> String.downcase(name)
        _ -> nil
      end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    existing_options =
      Repo.all(
        from o in Backend.Tables.FieldOption,
          where: o.field_id == ^field.id and o.alive == true
      )

    for opt <- existing_options, not MapSet.member?(desired_names, String.downcase(opt.name)) do
      Tables.delete_field_option!(workspace_id, actor.id, opt.id, %{
        "tableId" => table_id,
        "fieldId" => field.id
      })
    end
  end

  defp expand_table_indexes!(workspace_id, table_id, indexes, defer_index_builds) do
    fields =
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true
      )

    by_id = Map.new(fields, &{&1.id, &1})
    by_name = Map.new(fields, &{String.downcase(&1.name), &1})

    desired =
      for {index_name, raw_def} <- indexes,
          is_binary(index_name),
          into: %{} do
        {index_name, parse_index_declaration!(by_id, by_name, raw_def)}
      end

    existing = RowIndexes.list(table_id)
    existing_by_name = Map.new(existing, &{&1.name, &1})
    has_rows = table_has_live_rows?(table_id)
    defer? = defer_index_builds and has_rows

    Enum.reduce(desired, [], fn {index_name, {spec, staged?}}, pending_acc ->
      case Map.get(existing_by_name, index_name) do
        %{built: true} = idx ->
          if RowIndexes.spec(idx) == spec do
            pending_acc
          else
            RowIndexes.drop!(table_id, index_name)

            create_or_start_index!(
              workspace_id,
              table_id,
              index_name,
              spec,
              staged?,
              defer?,
              pending_acc
            )
          end

        %{built: false} = idx ->
          if RowIndexes.spec(idx) == spec do
            if staged?, do: pending_acc, else: [idx.id | pending_acc]
          else
            RowIndexes.drop!(table_id, index_name)

            create_or_start_index!(
              workspace_id,
              table_id,
              index_name,
              spec,
              staged?,
              defer?,
              pending_acc
            )
          end

        nil ->
          # If an existing index not in `desired` has the exact same spec, drop it first so
          # the renamed index can be created cleanly.
          case Enum.find(RowIndexes.list(table_id), fn idx ->
                 RowIndexes.spec(idx) == spec and not Map.has_key?(desired, idx.name)
               end) do
            nil -> :ok
            duplicate -> RowIndexes.drop!(table_id, duplicate.name)
          end

          create_or_start_index!(
            workspace_id,
            table_id,
            index_name,
            spec,
            staged?,
            defer?,
            pending_acc
          )
      end
    end)
    |> Enum.reverse()
  end

  defp create_or_start_index!(
         workspace_id,
         table_id,
         index_name,
         spec,
         staged?,
         defer?,
         pending_acc
       ) do
    cond do
      staged? ->
        RowIndexes.start!(workspace_id, table_id, index_name, spec)
        pending_acc

      defer? ->
        idx = RowIndexes.create!(workspace_id, table_id, index_name, spec)
        [idx.id | pending_acc]

      true ->
        RowIndexes.declare!(workspace_id, table_id, index_name, spec)
        pending_acc
    end
  end

  defp parse_index_declaration!(by_id, by_name, cols) when is_list(cols),
    do: {parse_index_columns!(by_id, by_name, cols), false}

  defp parse_index_declaration!(by_id, by_name, %{"fields" => cols} = map) when is_list(cols),
    do: {parse_index_columns!(by_id, by_name, cols), map["staged"] == true}

  defp parse_index_declaration!(_by_id, _by_name, other),
    do: raise(ArgumentError, "invalid index declaration #{inspect(other)}")

  defp parse_index_columns!(by_id, by_name, cols) do
    Enum.map(cols, fn
      %{"field" => ref} = item ->
        field = resolve_field!(by_id, by_name, ref)
        if item["direction"] == "desc", do: {field.id, :desc}, else: field.id

      ref when is_binary(ref) ->
        resolve_field!(by_id, by_name, ref).id

      other ->
        raise ArgumentError, "invalid index column #{inspect(other)}"
    end)
  end

  defp field_data_count(table_id, field_id) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*)
        FROM table_rows r
        JOIN blocks b ON b.id = r.id
        WHERE r.table_id = $1 AND b.alive = true AND r.cell_values ? $2::text
        """,
        [Ecto.UUID.dump!(table_id), field_id]
      )

    count
  end

  defp option_usage_count(table_id, %Field{type: :multi_select, id: field_id}, option_id) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*)
        FROM table_rows r
        JOIN blocks b ON b.id = r.id
        WHERE r.table_id = $1 AND b.alive = true
          AND jsonb_typeof(r.cell_values -> $2::text) = 'array'
          AND (r.cell_values -> $2::text) @> to_jsonb($3::text)
        """,
        [Ecto.UUID.dump!(table_id), field_id, option_id]
      )

    count
  end

  defp option_usage_count(table_id, %Field{id: field_id}, option_id) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*)
        FROM table_rows r
        JOIN blocks b ON b.id = r.id
        WHERE r.table_id = $1 AND b.alive = true AND r.cell_values ->> $2::text = $3::text
        """,
        [Ecto.UUID.dump!(table_id), field_id, option_id]
      )

    count
  end

  defp ensure_table_fields!(_actor, _workspace_id, _table_id, []), do: :ok

  defp ensure_table_fields!(actor, workspace_id, table_id, field_specs)
       when is_list(field_specs) do
    validate_declared_fields!(table_id, field_specs)

    existing =
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true
      )

    by_name = Map.new(existing, &{String.downcase(&1.name), &1})

    for {spec, idx} <- Enum.with_index(field_specs), is_map(spec) do
      name = spec["name"]
      type = spec["type"]

      if is_binary(name) and name != "" and is_binary(type) and type != "title" do
        field =
          case Map.get(by_name, String.downcase(name)) do
            %Field{} = found ->
              found

            nil ->
              field_id = Ecto.UUID.generate()

              rank =
                "b#{String.pad_leading(Integer.to_string(length(existing) + idx + 1), 6, "0")}"

              Tables.create_field!(workspace_id, actor.id, field_id, %{
                "tableId" => table_id,
                "name" => name,
                "type" => type,
                "rank" => rank,
                "config" => Map.get(spec, "config", %{})
              })

              Repo.get!(Field, field_id)
          end

        options = Map.get(spec, "options", [])

        if is_list(options) and field.type in [:select, :multi_select, :status] do
          ensure_field_options!(actor, workspace_id, table_id, field, options)
        end
      end
    end

    :ok
  end

  defp ensure_field_options!(actor, workspace_id, table_id, field, options) do
    existing =
      Repo.all(
        from o in Backend.Tables.FieldOption,
          where: o.field_id == ^field.id and o.alive == true,
          select: o.name
      )
      |> MapSet.new(&String.downcase/1)

    for {opt, idx} <- Enum.with_index(options) do
      {opt_name, opt_color} =
        case opt do
          name when is_binary(name) -> {name, nil}
          %{"name" => name} = m when is_binary(name) -> {name, m["color"]}
          _ -> {nil, nil}
        end

      if is_binary(opt_name) and opt_name != "" and
           not MapSet.member?(existing, String.downcase(opt_name)) do
        rank =
          "a#{String.pad_leading(Integer.to_string(MapSet.size(existing) + idx + 1), 6, "0")}"

        attrs =
          %{
            "tableId" => table_id,
            "fieldId" => field.id,
            "name" => opt_name,
            "rank" => rank
          }
          |> then(&if(is_binary(opt_color), do: Map.put(&1, "color", opt_color), else: &1))

        Tables.create_field_option!(workspace_id, actor.id, Ecto.UUID.generate(), attrs)
      end
    end
  end

  defp ensure_table_indexes!(_workspace_id, _table_id, indexes)
       when not is_map(indexes) or map_size(indexes) == 0,
       do: :ok

  defp ensure_table_indexes!(workspace_id, table_id, indexes) do
    fields =
      Repo.all(
        from f in Field,
          where: f.workspace_id == ^workspace_id and f.table_id == ^table_id and f.alive == true
      )

    by_id = Map.new(fields, &{&1.id, &1})
    by_name = Map.new(fields, &{String.downcase(&1.name), &1})
    existing = RowIndexes.list(table_id)
    existing_by_name = Map.new(existing, &{&1.name, &1})

    for {index_name, raw_def} <- indexes, is_binary(index_name) do
      unless Map.has_key?(existing_by_name, index_name) do
        {spec, _staged?} = parse_index_declaration!(by_id, by_name, raw_def)
        already_covered = Enum.any?(existing, fn idx -> RowIndexes.spec(idx) == spec end)

        unless already_covered do
          RowIndexes.declare!(workspace_id, table_id, index_name, spec)
        end
      end
    end

    :ok
  end

  defp resolve_field!(by_id, by_name, ref) do
    Map.get(by_id, ref) || Map.get(by_name, String.downcase(ref)) ||
      raise ArgumentError, "unknown field #{inspect(ref)} in index declaration"
  end

  defp validate_functions_bundle!(functions) do
    if byte_size(functions) > 1_000_000 do
      raise ArgumentError, "functions bundle exceeds 1 MB limit"
    end

    :ok
  end

  defp validate_ui_bundles!(ui) do
    if map_size(ui) > 20 do
      raise ArgumentError, "at most 20 UI entries are allowed"
    end

    for {entry, html} <- ui do
      unless is_binary(entry) and Regex.match?(~r/^[a-zA-Z0-9_-]{1,64}$/, entry) and
               is_binary(html) and byte_size(html) <= 2_000_000 do
        raise ArgumentError,
              "UI entry #{inspect(entry)} must have a valid name and HTML string up to 2 MB"
      end
    end

    :ok
  end

  defp update_app_properties!(actor, %Block{type: :app} = app_block, patch) do
    current = %{
      "functionsHash" => app_block.properties["functionsHash"],
      "uiHashes" => app_block.properties["uiHashes"] || %{},
      "tables" => bound_tables(app_block),
      "icon" => app_block.properties["icon"]
    }

    next_props = Map.merge(current, patch)

    ops = [
      %{
        "command" => "update",
        "pointer" => %{
          "table" => "block",
          "id" => app_block.id,
          "workspaceId" => app_block.workspace_id
        },
        "path" => [],
        "args" => %{"properties" => next_props}
      }
    ]

    result =
      Backend.Operations.Apply.allowing_app_bundle_hashes(fn ->
        PageWrites.submit(actor, app_block.workspace_id, ops, "apps")
      end)

    case result do
      {:ok, _} -> Repo.get!(Block, app_block.id)
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end
  end

  ## App Keys (CLI deploy tokens & external Tier 4 client keys)

  @doc """
  Creates a new app key (`kind`: `"deploy"` or `"server"`). Returns `{key, raw_token}` —
  `raw_token` is only returned once on creation.
  """
  def create_key!(actor, %Block{type: :app} = app_block, attrs) do
    unless can_manage_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    kind = Map.get(attrs, "kind", "server")
    unless kind in ["deploy", "server"], do: raise(ArgumentError, "invalid key kind")
    name = Map.get(attrs, "name", "") |> to_string() |> String.trim()
    name = if name == "", do: "#{kind} key", else: name

    if Map.get(attrs, "asUserId") not in [nil, ""] do
      raise ArgumentError, "server and deploy keys cannot specify asUserId; use OAuth for user access"
    end

    prefix = if kind == "deploy", do: "dk_deploy_", else: "dk_server_"
    secret = :crypto.strong_rand_bytes(@token_bytes) |> Base.url_encode64(padding: false)
    raw_token = prefix <> secret
    token_prefix = String.slice(raw_token, 0, 16)
    token_hash = :crypto.hash(:sha256, raw_token)

    key =
      %Key{}
      |> Key.changeset(%{
        workspace_id: app_block.workspace_id,
        app_block_id: app_block.id,
        name: name,
        kind: kind,
        token_prefix: token_prefix,
        token_hash: token_hash,
        as_user_id: nil,
        created_by: actor.id
      })
      |> Repo.insert!()

    {key, raw_token}
  end

  def list_keys(app_block_id) do
    Repo.all(
      from k in Key,
        where: k.app_block_id == ^app_block_id and is_nil(k.revoked_at),
        order_by: [desc: k.inserted_at]
    )
    |> Enum.map(&serialize_key/1)
  end

  def revoke_key!(actor, %Block{type: :app} = app_block, key_id) do
    unless can_manage_app?(actor, app_block), do: raise(BackendWeb.ForbiddenError)

    key =
      Repo.get_by!(Key,
        id: key_id,
        app_block_id: app_block.id,
        workspace_id: app_block.workspace_id
      )

    key
    |> Key.changeset(%{revoked_at: DateTime.utc_now()})
    |> Repo.update!()

    :ok
  end

  def authenticate_key(raw_token, expected_kind)
      when is_binary(raw_token) and expected_kind in ["deploy", "server"] do
    hash = :crypto.hash(:sha256, raw_token)

    case Repo.one(
           from k in Key,
             where: k.token_hash == ^hash and k.kind == ^expected_kind and is_nil(k.revoked_at)
         ) do
      %Key{} = key ->
        now = DateTime.utc_now()

        if is_nil(key.last_used_at) or DateTime.diff(now, key.last_used_at, :second) >= 60 do
          Repo.update_all(
            from(k in Key, where: k.id == ^key.id),
            set: [last_used_at: now]
          )
        end

        {:ok, key}

      nil ->
        :error
    end
  end

  def authenticate_key(_, _), do: :error

  def serialize_key(%Key{} = key) do
    %{
      id: key.id,
      name: key.name,
      kind: key.kind,
      tokenPrefix: key.token_prefix,
      asUserId: key.as_user_id,
      lastUsedAt: key.last_used_at,
      insertedAt: key.inserted_at
    }
  end
end
