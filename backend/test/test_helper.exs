ExUnit.start(exclude: [:load, :meilisearch])

unless System.get_env("MIX_TEST_PARTITION") in ["_msg_load", "_apps_load"] do
  Ecto.Adapters.SQL.Sandbox.mode(Backend.Repo, :manual)
end
