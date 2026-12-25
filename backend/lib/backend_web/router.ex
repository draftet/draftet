defmodule BackendWeb.Router do
  use BackendWeb, :router
  import BackendWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {BackendWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug :fetch_current_user
  end

  pipeline :authenticated_api do
    plug :require_authenticated_user
  end

  # Binary file transfer endpoints accept any `Accept` header (e.g. `video/mp4`, `application/pdf`)
  # and authorize either via `Authorization: Bearer` or a short-lived signed transfer token.
  pipeline :file_transfer do
    plug :fetch_current_user
  end

  pipeline :spa do
    plug :put_secure_browser_headers
  end

  scope "/", BackendWeb do
    pipe_through :browser

    get "/auth/oidc/callback/:connection_id", OidcAuthController, :callback
    get "/auth/oidc/test/:token", OidcAuthController, :test_request
    get "/auth/oidc/:workspace/:connection_id", OidcAuthController, :request
  end

  scope "/auth/oidc", BackendWeb do
    post "/backchannel-logout/:connection_id", OidcAuthController, :backchannel_logout
  end

  pipeline :scim do
    plug BackendWeb.ScimAuth
  end

  scope "/scim/v2", BackendWeb do
    pipe_through :scim

    get "/ServiceProviderConfig", ScimController, :service_provider_config
    get "/ResourceTypes", ScimController, :resource_types
    get "/Schemas", ScimController, :schemas

    get "/Users", ScimController, :list_users
    post "/Users", ScimController, :create_user
    get "/Users/:id", ScimController, :get_user
    put "/Users/:id", ScimController, :replace_user
    patch "/Users/:id", ScimController, :patch_user
    delete "/Users/:id", ScimController, :delete_user

    get "/Groups", ScimController, :list_groups
    post "/Groups", ScimController, :create_group
    get "/Groups/:id", ScimController, :get_group
    put "/Groups/:id", ScimController, :replace_group
    patch "/Groups/:id", ScimController, :patch_group
    delete "/Groups/:id", ScimController, :delete_group
  end

  pipeline :agent_api do
    plug :accepts, ["json"]
    plug BackendWeb.AgentApiAuth
  end

  pipeline :app_deploy_api do
    plug :accepts, ["json"]
    plug BackendWeb.AppKeyAuth, kind: "deploy"
  end

  pipeline :app_client_api do
    plug :accepts, ["json"]
    plug BackendWeb.AppApiAuth
  end

  pipeline :cli_api do
    plug :accepts, ["json"]
    plug BackendWeb.CliAuthPlug
  end

  pipeline :cell_control_api do
    plug :accepts, ["json"]
    plug BackendWeb.CellControlAuth
  end

  pipeline :metrics do
    plug BackendWeb.CellControlAuth, :metrics_token
  end

  # For Prometheus (404 unless METRICS_TOKEN is configured).
  scope "/internal", BackendWeb do
    pipe_through :metrics

    get "/metrics", MetricsController, :show
  end

  # Internal Cell Control API (disabled/404 unless CELL_CONTROL_SECRET is configured).
  scope "/internal/cell/v1", BackendWeb do
    pipe_through :cell_control_api

    get "/health", CellControlController, :health
    get "/workspaces/:workspace_id/limits", CellControlController, :show_limits
    put "/workspaces/:workspace_id/limits", CellControlController, :update_limits
    put "/workspaces/:workspace_id/state", CellControlController, :update_state
    get "/workspaces/:workspace_id/usage", CellControlController, :show_usage
  end

  scope "/.well-known", BackendWeb do
    pipe_through :api

    get "/oauth-authorization-server", OAuthController, :metadata
    get "/oauth-authorization-server/*path", OAuthController, :metadata
    get "/oauth-protected-resource", OAuthController, :resource_metadata
    get "/oauth-protected-resource/*path", OAuthController, :resource_metadata
  end

  # For programs acting as agents.
  scope "/api/agent/v1", BackendWeb do
    pipe_through :agent_api

    get "/me", AgentApiController, :me
    get "/sessions", AgentApiController, :sessions
    post "/sessions", AgentApiController, :create
    get "/sessions/:id", AgentApiController, :show
    patch "/sessions/:id", AgentApiController, :update
    put "/sessions/:session_id/activities/:id", AgentApiController, :put_activity
    post "/sessions/:session_id/activities/:id/stream", AgentApiController, :stream
    post "/events/ack", AgentApiController, :ack
    post "/mcp", AgentMcpController, :handle
    get "/mcp", AgentMcpController, :unsupported
    delete "/mcp", AgentMcpController, :unsupported
  end

  # App CLI deploy & schema endpoints (`BackendWeb.AppController`, deploy key).
  scope "/api/app/v1", BackendWeb do
    pipe_through :app_deploy_api

    get "/:app_id/schema", AppController, :cli_schema
    post "/:app_id/deploy", AppController, :cli_deploy
    get "/:app_id/deployments", AppController, :cli_deployments
    get "/:app_id/deployments/:deployment_id", AppController, :cli_deployment
  end

  # External Tier 4 app client endpoints (`BackendWeb.AppController`, client key).
  scope "/api/app/v1", BackendWeb do
    pipe_through :app_client_api

    post "/:app_id/query", AppController, :client_query
    post "/:app_id/mutation", AppController, :client_mutation
    post "/:app_id/action", AppController, :client_action
  end

  # User-authenticated `draftet-app` CLI workspace endpoints (`BackendWeb.CliController`, `dk_cli_...`).
  scope "/api/cli/v1", BackendWeb do
    pipe_through :cli_api

    get "/whoami", CliController, :whoami
    post "/logout", CliController, :logout
    get "/spaces", CliController, :list_spaces
    get "/apps", CliController, :list_apps
    post "/apps", CliController, :create_app
    get "/apps/:app_id/tables", CliController, :list_shareable_tables
    post "/apps/:app_id/tables/:table_id/share", CliController, :share_table
  end

  scope "/api", BackendWeb do
    pipe_through :api

    get "/health", HealthController, :show
    get "/auth/config", AuthController, :config
    post "/auth/register", AuthController, :register
    post "/auth/login", AuthController, :login
    post "/auth/logout", AuthController, :logout
    get "/auth/:workspace/methods", AuthController, :methods
    post "/auth/sso/exchange", AuthController, :exchange_sso
    get "/oauth/clients/:client_id", OAuthController, :client
    post "/oauth/register", OAuthController, :register
    post "/oauth/token", OAuthController, :token
    post "/oauth/revoke", OAuthController, :revoke
    get "/app/oauth/clients/:client_id", AppOAuthController, :client
    post "/app/oauth/token", AppOAuthController, :token
    post "/app/oauth/revoke", AppOAuthController, :revoke
    post "/cli/device-code", CliController, :create_device_code
    post "/cli/device-token", CliController, :poll_device_token

    pipe_through :authenticated_api

    get "/auth/me", AuthController, :me
    get "/auth/sessions", AuthController, :sessions
    delete "/auth/sessions/:id", AuthController, :revoke_session
    post "/auth/sessions/revoke-others", AuthController, :revoke_other_sessions
    post "/oauth/authorize", OAuthController, :authorize
    post "/app/oauth/authorize", AppOAuthController, :authorize
    get "/cli/device-code/:user_code", CliController, :show_device_code
    post "/cli/device-code/:user_code/approve", CliController, :approve_device_code
    post "/cli/device-code/:user_code/deny", CliController, :deny_device_code
    get "/cli/tokens", CliController, :list_tokens
    delete "/cli/tokens/:id", CliController, :revoke_token
    get "/workspaces/:workspace_id/auth-connections", AuthConnectionController, :index
    patch "/workspaces/:workspace_id/auth-policy", AuthConnectionController, :update_policy
    get "/workspaces/:workspace_id/history-settings", HistorySettingsController, :show
    patch "/workspaces/:workspace_id/history-settings", HistorySettingsController, :update
    get "/workspaces/:workspace_id/trash-settings", TrashController, :show_settings
    patch "/workspaces/:workspace_id/trash-settings", TrashController, :update_settings
    get "/workspaces/:workspace_id/trash", TrashController, :index
    post "/workspaces/:workspace_id/trash/:kind/:id/restore", TrashController, :restore
    delete "/workspaces/:workspace_id/trash/:kind/:id", TrashController, :delete
    get "/workspaces/:workspace_id/usage", WorkspaceUsageController, :show
    post "/workspaces/:workspace_id/usage/reconcile", WorkspaceUsageController, :reconcile

    patch "/workspaces/:workspace_id/personal-space-limits",
          WorkspaceUsageController,
          :update_personal_space_limits
    get "/theme", ThemeController, :show
    put "/theme", ThemeController, :update_user
    put "/workspaces/:workspace_id/theme", ThemeController, :update_workspace
    get "/colors", ColorController, :index
    post "/colors", ColorController, :create
    put "/colors/order", ColorController, :reorder
    patch "/colors/:id", ColorController, :update
    get "/emojis", EmojiController, :index
    post "/emojis", EmojiController, :create
    delete "/emojis/:id", EmojiController, :delete
    post "/workspaces/:workspace_id/auth-connections", AuthConnectionController, :create
    patch "/workspaces/:workspace_id/auth-connections/:id", AuthConnectionController, :update

    post "/workspaces/:workspace_id/auth-connections/:id/activate",
         AuthConnectionController,
         :activate

    post "/workspaces/:workspace_id/auth-connections/:id/disable",
         AuthConnectionController,
         :disable

    post "/workspaces/:workspace_id/auth-connections/:id/test",
         AuthConnectionController,
         :test

    delete "/workspaces/:workspace_id/auth-connections/:id", AuthConnectionController, :delete

    post "/workspaces/:workspace_id/auth-connections/:id/group-mappings",
         AuthConnectionController,
         :create_group_mapping

    delete "/workspaces/:workspace_id/auth-connections/:id/group-mappings/:mapping_id",
           AuthConnectionController,
           :delete_group_mapping

    post "/workspaces/:workspace_id/auth-connections/:id/group-mappings/preview",
         AuthConnectionController,
         :preview_group_mappings

    get "/workspaces/:workspace_id/scim-tokens", AuthConnectionController, :scim_tokens
    post "/workspaces/:workspace_id/scim-tokens", AuthConnectionController, :create_scim_token
    delete "/workspaces/:workspace_id/scim-tokens/:id", AuthConnectionController, :revoke_scim_token

    get "/workspaces/:workspace_id/members/:user_id/auth",
        AuthConnectionController,
        :member_auth

    delete "/workspaces/:workspace_id/members/:user_id/identities/:identity_id",
           AuthConnectionController,
           :unlink_member_identity

    delete "/workspaces/:workspace_id/members/:user_id/sessions/:session_id",
           AuthConnectionController,
           :revoke_member_session

    post "/workspaces/:workspace_id/members/:user_id/sessions/revoke-all",
         AuthConnectionController,
         :revoke_all_member_sessions
    get "/bootstrap", BootstrapController, :show
    get "/sidebar", SidebarController, :show
    get "/workspaces/:workspace_id/search", SearchController, :index
    post "/pages/catch-up", PageSyncController, :catch_up
    get "/pages/:page_id/content", PageSyncController, :load
    get "/pages/:page_id/activity", PageHistoryController, :index
    get "/pages/:page_id/activity/:entry_id/page", PageHistoryController, :show_page
    post "/pages/:page_id/activity/:entry_id/restore", PageHistoryController, :restore
    get "/pages/:page_id/branches", BranchController, :index
    post "/pages/:page_id/branches", BranchController, :create
    post "/branches/:id/preview", BranchController, :preview
    post "/branches/:id/merge", BranchController, :merge
    post "/branches/:id/update", BranchController, :update
    post "/branches/:id/close", BranchController, :close
    get "/sync/table/:table_id", TableSyncController, :show
    get "/workspaces/:workspace_id/table-catalog", TableSyncController, :catalog
    get "/workspaces/:workspace_id/cell-conflicts", CellConflictController, :index
    delete "/cell-conflicts/:id", CellConflictController, :delete
    get "/workspaces/:workspace_id/views", ViewSettingsController, :usable
    get "/workspaces/:workspace_id/views/:view_id/state", ViewSettingsController, :state
    get "/workspaces/:workspace_id/tables/:table_id/structure", DatabaseController, :show
    patch "/workspaces/:workspace_id/tables/:table_id/settings", DatabaseController, :update_settings
    post "/workspaces/:workspace_id/tables/:table_id/indexes", DatabaseController, :create_index

    post "/workspaces/:workspace_id/tables/:table_id/views/:view_id/index-check",
         DatabaseController,
         :index_check

    delete "/workspaces/:workspace_id/tables/:table_id/indexes/:index_id",
           DatabaseController,
           :delete_index

    get "/tables/:table_id", TableSyncController, :metadata
    post "/tables/:table_id/query", TableSyncController, :query
    post "/tables/:table_id/groups", TableSyncController, :groups
    get "/tables/:table_id/sync", TableSyncController, :sync
    get "/tables/:table_id/changes", TableSyncController, :changes
    get "/tasks", TaskController, :index
    post "/tasks/views", TaskController, :create_view
    put "/tasks/views/reorder", TaskController, :reorder_views
    patch "/tasks/views/:id", TaskController, :update_view
    delete "/tasks/views/:id", TaskController, :delete_view
    get "/tasks/:id/subtasks", TaskController, :subtasks
    get "/agents", AgentController, :index
    patch "/agents/:id", AgentController, :update
    get "/agents/:agent_id/connections", AgentController, :connections
    get "/agents/:agent_id/access", AgentController, :access
    post "/agents/:agent_id/access", AgentController, :grant_access
    delete "/agents/:agent_id/access", AgentController, :revoke_access
    get "/agents/:agent_id/triggers", AgentController, :triggers
    post "/agents/:agent_id/triggers", AgentController, :create_trigger
    patch "/agents/:agent_id/triggers/:id", AgentController, :update_trigger
    delete "/agents/:agent_id/triggers/:id", AgentController, :delete_trigger
    delete "/agents/:agent_id/connections/:id", AgentController, :revoke_connection
    get "/agent-sessions", AgentController, :sessions
    post "/agent-sessions", AgentController, :start
    get "/agent-sessions/:id", AgentController, :show
    post "/agent-sessions/:id/messages", AgentController, :message
    delete "/agent-sessions/:id/messages/:activity_id", AgentController, :remove_message
    post "/agent-sessions/:id/respond", AgentController, :respond
    post "/agent-sessions/:id/stop", AgentController, :stop
    post "/agent-sessions/:id/finish", AgentController, :finish
    post "/agent-sessions/:id/review", AgentController, :review
    get "/agent-sessions/:id/shares", AgentController, :shares
    get "/agent-sessions/:id/html/:activity_id", AgentController, :html
    post "/agent-sessions/:id/shares", AgentController, :share
    delete "/agent-sessions/:id/shares/:share_id", AgentController, :unshare
    post "/agent-sessions/:id/visibility", AgentController, :visibility
    get "/workspaces/:workspace_id/people", PeopleController, :index
    post "/files", FileController, :create
    post "/files/uploads", FileController, :create_upload
    post "/files/uploads/:id/complete", FileController, :complete_upload
    delete "/files/uploads/:id", FileController, :abort_upload
    get "/files/:id/url", FileController, :url
    delete "/files/:id", FileController, :delete
    post "/authorization/:workspace_id/effective", AuthorizationController, :effective

    get "/permissions/:workspace_id", PermissionController, :index
    get "/permissions/:workspace_id/settings", PermissionController, :settings
    post "/permissions/:workspace_id/spaces", PermissionController, :create_space
    patch "/permissions/:workspace_id/spaces/:id", PermissionController, :update_space
    delete "/permissions/:workspace_id/spaces/:id", PermissionController, :delete_space
    post "/permissions/:workspace_id/roles", PermissionController, :create_role
    patch "/permissions/:workspace_id/roles/:id", PermissionController, :update_role
    delete "/permissions/:workspace_id/roles/:id", PermissionController, :delete_role
    post "/permissions/:workspace_id/groups", PermissionController, :create_group
    patch "/permissions/:workspace_id/groups/:id", PermissionController, :update_group
    delete "/permissions/:workspace_id/groups/:id", PermissionController, :delete_group
    post "/permissions/:workspace_id/groups/:id/members", PermissionController, :add_group_member

    delete "/permissions/:workspace_id/groups/:id/members/:user_id",
           PermissionController,
           :remove_group_member

    post "/permissions/:workspace_id/bindings", PermissionController, :create_binding
    patch "/permissions/:workspace_id/bindings/:id", PermissionController, :update_binding
    delete "/permissions/:workspace_id/bindings/:id", PermissionController, :delete_binding
    post "/permissions/:workspace_id/members", PermissionController, :add_member
    patch "/permissions/:workspace_id/members/:id", PermissionController, :update_member

    post "/permissions/:workspace_id/members/:id/password",
         PermissionController,
         :set_member_password

    delete "/permissions/:workspace_id/members/:id", PermissionController, :delete_member

    patch "/permissions/:workspace_id/resources/:id",
          PermissionController,
          :update_resource

    get "/permissions/:workspace_id/resources/:id/access",
        PermissionController,
        :resource_access

    get "/permissions/:workspace_id/resources/:id/share",
        PermissionController,
        :resource_share

    get "/permissions/:workspace_id/resources/:id/actions",
        PermissionController,
        :resource_actions

    get "/permissions/:workspace_id/resources/:id/explain", PermissionController, :explain

    get "/permissions/:workspace_id/views/:view_id", ViewSettingsController, :show

    # App Dashboard, Data Bindings, Deployments, Function Runner, and Keys (`Backend.Apps`).
    get "/apps/:app_id", AppController, :show
    patch "/apps/:app_id/settings", AppController, :update_settings
    post "/apps/:app_id/files", AppController, :upload_file
    post "/apps/:app_id/files/uploads", AppController, :create_file_upload
    post "/apps/:app_id/files/uploads/:id/complete", AppController, :complete_file_upload
    delete "/apps/:app_id/files/uploads/:id", AppController, :abort_file_upload
    get "/apps/:app_id/bindable-tables", AppController, :bindable_tables
    post "/apps/:app_id/tables", AppController, :add_table
    delete "/apps/:app_id/tables/:alias", AppController, :remove_table
    post "/apps/:app_id/tables/:table_id/grant", AppController, :grant_table_access
    post "/apps/:app_id/deployments/:deployment_id/rollback", AppController, :rollback
    delete "/apps/:app_id/deployments/:deployment_id", AppController, :delete_deployment
    post "/apps/:app_id/run", AppController, :run_function
    post "/apps/:app_id/keys", AppController, :create_key
    delete "/apps/:app_id/keys/:key_id", AppController, :revoke_key
    post "/apps/:app_id/oauth-clients", AppController, :create_oauth_client
    patch "/apps/:app_id/oauth-clients/:client_id", AppController, :update_oauth_client
    delete "/apps/:app_id/oauth-clients/:client_id", AppController, :delete_oauth_client
    delete "/apps/:app_id/oauth-grants/:grant_id", AppController, :revoke_oauth_grant

    # Notifications, Push Subscriptions, and Date Reminders (`Backend.Notifications`).
    get "/notifications", NotificationController, :index
    get "/notifications/unread-count", NotificationController, :unread_count
    post "/notifications/read-all", NotificationController, :mark_all_read
    get "/notifications/preferences", NotificationController, :show_preferences
    patch "/notifications/preferences", NotificationController, :update_preferences
    get "/notifications/wakeup/:id", NotificationController, :wakeup
    post "/notifications/:id/read", NotificationController, :mark_read
    post "/notifications/:id/unread", NotificationController, :mark_unread
    post "/notifications/:id/archive", NotificationController, :archive
    post "/notifications/:id/unarchive", NotificationController, :unarchive
    post "/notifications/:id/snooze", NotificationController, :snooze

    get "/push/vapid-public-key", NotificationController, :vapid_public_key
    get "/push/subscriptions", NotificationController, :list_subscriptions
    post "/push/subscriptions", NotificationController, :create_subscription
    delete "/push/subscriptions/:id", NotificationController, :delete_subscription

    get "/tables/:table_id/reminders", NotificationController, :list_table_reminders

    put "/tables/:table_id/rows/:row_id/fields/:field_id/reminder",
        NotificationController,
        :put_date_reminder

    delete "/tables/:table_id/rows/:row_id/fields/:field_id/reminder",
           NotificationController,
           :delete_date_reminder
  end

  scope "/api", BackendWeb do
    pipe_through :file_transfer

    get "/files/:id", FileController, :show
    put "/files/uploads/:id", FileController, :upload_local
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:backend, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: BackendWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  scope "/", BackendWeb do
    pipe_through :spa

    get "/", SpaController, :index
    get "/*path", SpaController, :index
  end
end
