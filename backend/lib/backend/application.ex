defmodule Backend.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Backend.Monitoring.Handlers.attach()

    children =
      [
        BackendWeb.Telemetry,
        Backend.Repo
      ] ++
        if(Backend.Monitoring.Metrics.enabled?(), do: [Backend.Monitoring.Metrics], else: []) ++
        endurant() ++
        [
          {DNSCluster, query: Application.get_env(:backend, :dns_cluster_query) || :ignore},
          {Phoenix.PubSub, name: Backend.PubSub},
          Backend.Limits.Store,
          Backend.Usage.Tracker,
          {Task.Supervisor, name: BackendWeb.RequestSupervisor},
          BackendWeb.Presence,
          Backend.Tables.Changes.Pruner,
          {Registry, keys: :unique, name: Backend.WorkspaceDelivery.SessionRegistry},
          {Registry, keys: :unique, name: Backend.Files.UploadRegistry},
          Backend.WorkspaceDelivery.Leases,
          {DynamicSupervisor,
           strategy: :one_for_one, name: Backend.WorkspaceDelivery.DispatcherSupervisor},
          {DynamicSupervisor,
           strategy: :one_for_one, name: Backend.WorkspaceDelivery.SessionSupervisor},
          Backend.WorkspaceDelivery.Coordinator,
          Backend.LiveQueries.Owners,
          Backend.LiveQueries.Placement,
          {DynamicSupervisor, strategy: :one_for_one, name: Backend.LiveQueries.Supervisor},
          {Task.Supervisor, name: Backend.LiveQueries.Tasks},
          Backend.LiveQueries.Slots,
          Backend.Functions.CacheStore,
          Backend.Functions.Runners,
          Backend.Functions.Turns,
          Backend.Agents.Streams,
          {Task.Supervisor, name: Backend.Search.TaskSupervisor},
          Backend.Search.Queue
        ] ++
        search_boot_tasks() ++
        clear_agent_connections() ++
        [
          # Start to serve requests, typically the last entry
          BackendWeb.Endpoint
        ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Backend.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Ensure external search backends (e.g. Meilisearch) initialize index settings on boot.
  defp search_boot_tasks do
    if Application.get_env(:backend, :search_ensure_ready_on_boot, true) and
         Backend.Search.backend() != Backend.Search.Postgres do
      [
        Supervisor.child_spec(
          {Task,
           fn ->
             _ = Backend.Search.ensure_ready()
           end},
          id: :search_ensure_ready,
          restart: :temporary
        )
      ]
    else
      []
    end
  end

  # Agents' sockets don't survive a restart: they are offline until they connect again.
  defp clear_agent_connections do
    if Application.get_env(:backend, :clear_agent_connections, true) do
      [
        Supervisor.child_spec({Task, &Backend.Agents.Delivery.clear_connections/0},
          id: :clear_agent_connections
        )
      ]
    else
      []
    end
  end

  defp endurant do
    if Application.get_env(:backend, :endurant_enabled, true) do
      [
        %{
          id: Endurant,
          start:
            {Endurant, :start_link,
             [
               [
                 repo: Backend.Repo,
                 db_log: false,
                 queues: [
                   maintenance: [
                     concurrency: 1,
                     cached_limit: 10,
                     cached_ttl_ms: 60_000,
                     poll_interval: 1_000
                   ],
                   row_indexes: [
                     concurrency: 2,
                     cached_limit: 10,
                     cached_ttl_ms: 60_000,
                     poll_interval: 1_000
                   ],
                   app_deployments: [
                     concurrency: 2,
                     cached_limit: 10,
                     cached_ttl_ms: 60_000,
                     poll_interval: 1_000
                   ],
                   push_notifications: [
                     concurrency: 4,
                     cached_limit: 50,
                     cached_ttl_ms: 60_000,
                     poll_interval: 1_000
                   ]
                 ],
                 crons: [
                   [
                     name: "authentication_cleanup",
                     workflow: Backend.Workflows.AuthenticationCleanup,
                     expr: "0 0 * * * *",
                     input: %{},
                     timezone: "Etc/UTC",
                     status: :active
                   ],
                   [
                     name: "file_cleanup",
                     workflow: Backend.Workflows.FileCleanup,
                     expr: "0 15 * * * *",
                     input: %{},
                     timezone: "Etc/UTC",
                     status: :active
                   ],
                   [
                     name: "usage_reconcile",
                     workflow: Backend.Workflows.UsageReconcile,
                     expr: "0 30 * * * *",
                     input: %{},
                     timezone: "Etc/UTC",
                     status: :active
                   ],
                   [
                     name: "trash_cleanup",
                     workflow: Backend.Workflows.TrashCleanup,
                     expr: "0 45 * * * *",
                     input: %{},
                     timezone: "Etc/UTC",
                     status: :active
                   ],
                   [
                     name: "reminder_dispatch",
                     workflow: Backend.Workflows.ReminderDispatch,
                     expr: "0 * * * * *",
                     input: %{},
                     timezone: "Etc/UTC",
                     status: :active
                   ]
                 ],
                 pruner: [
                   enabled: true,
                   retention_ms: 30 * 24 * 60 * 60 * 1_000,
                   batch_size: 100,
                   scan_ms: 60_000
                 ]
               ]
             ]}
        }
      ]
    else
      []
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    BackendWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
