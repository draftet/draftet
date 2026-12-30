defmodule Backend.FunctionsActionsTest do
  use BackendWeb.ConnCase, async: false

  alias Backend.Accounts
  alias Backend.Apps
  alias Backend.Apps.App
  alias Backend.Blocks
  alias Backend.Functions
  alias Backend.Functions.Http

  # Minimal valid 1x1 transparent PNG.
  @tiny_png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0,
              1, 8, 6, 0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 96,
              0, 0, 0, 2, 0, 1, 226, 33, 188, 51, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130>>

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Owner",
        email: "action-owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "ActionTest"
      })

    token = Accounts.generate_workspace_session(owner)
    app_block = Blocks.create_child!(root, owner, %{type: :app, text: "Recipe Importer"})

    on_exit(fn ->
      Application.delete_env(:backend, :action_http_adapter)
      Application.delete_env(:backend, :action_http_resolver)
    end)

    %{
      owner: owner,
      workspace: workspace,
      root: root,
      app_block: app_block,
      auth_conn: put_req_header(build_conn(), "authorization", "Bearer #{token}")
    }
  end

  describe "Http SSRF & network policy" do
    test "public_ip?/1 blocks loopback, RFC1918, CGNAT, metadata, multicast, and IPv6 local ranges" do
      blocked = [
        {0, 0, 0, 0},
        {10, 0, 0, 1},
        {100, 64, 0, 1},
        {100, 127, 255, 254},
        {127, 0, 0, 1},
        {169, 254, 169, 254},
        {172, 16, 0, 1},
        {172, 31, 255, 255},
        {192, 168, 1, 1},
        {224, 0, 0, 1},
        {255, 255, 255, 255},
        {0, 0, 0, 0, 0, 0, 0, 0},
        {0, 0, 0, 0, 0, 0, 0, 1},
        {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
        {0xFC00, 0, 0, 0, 0, 0, 0, 1},
        {0xFE80, 0, 0, 0, 0, 0, 0, 1},
        {0xFF02, 0, 0, 0, 0, 0, 0, 1}
      ]

      for ip <- blocked do
        refute Http.public_ip?(ip), "expected #{inspect(ip)} to be blocked"
      end

      allowed = [
        {1, 1, 1, 1},
        {8, 8, 8, 8},
        {93, 184, 216, 34},
        {172, 32, 0, 1},
        {100, 128, 0, 1},
        {0x2606, 0x2800, 0x0220, 0x0001, 0x0248, 0x1893, 0x25C8, 0x1946}
      ]

      for ip <- allowed do
        assert Http.public_ip?(ip), "expected #{inspect(ip)} to be allowed"
      end
    end

    test "check_policy/2 enforces off, allowlist (exact & wildcard), and unrestricted modes" do
      off_app = %App{network_mode: "off", allowed_origins: []}
      assert {:error, msg} = Http.check_policy(off_app, URI.parse("https://example.com/a"))
      assert msg =~ "disabled"

      allow_app = %App{
        network_mode: "allowlist",
        allowed_origins: ["https://api.example.com", "https://*.recipes.test"]
      }

      assert :ok = Http.check_policy(allow_app, URI.parse("https://api.example.com/v1/items"))
      assert :ok = Http.check_policy(allow_app, URI.parse("https://sub.recipes.test/pasta"))
      assert :ok = Http.check_policy(allow_app, URI.parse("https://a.b.recipes.test/pasta"))

      assert {:error, _} = Http.check_policy(allow_app, URI.parse("https://recipes.test/pasta"))
      assert {:error, _} = Http.check_policy(allow_app, URI.parse("http://api.example.com/v1"))
      assert {:error, _} = Http.check_policy(allow_app, URI.parse("https://evil.example.com/"))

      open_app = %App{network_mode: "unrestricted", allowed_origins: []}
      assert :ok = Http.check_policy(open_app, URI.parse("https://anything.example.org/foo"))
      assert {:error, _} = Http.check_policy(open_app, URI.parse("file:///etc/passwd"))
    end

    test "App.settings_changeset/2 normalizes origins and rejects paths or credentials" do
      cs =
        App.settings_changeset(%App{}, %{
          network_mode: "allowlist",
          allowed_origins: [
            "HTTPS://API.Example.com:443/",
            "https://*.Sub.Example.org",
            "https://api.example.com"
          ],
          allow_external_images: true
        })

      assert cs.valid?

      assert Ecto.Changeset.get_change(cs, :allowed_origins) == [
               "https://api.example.com",
               "https://*.sub.example.org"
             ]

      bad_path =
        App.settings_changeset(%App{}, %{
          network_mode: "allowlist",
          allowed_origins: ["https://example.com/path"]
        })

      refute bad_path.valid?

      bad_creds =
        App.settings_changeset(%App{}, %{
          network_mode: "allowlist",
          allowed_origins: ["https://user:pass@example.com"]
        })

      refute bad_creds.valid?
    end
  end

  describe "V8 actions, fetch, ctx.runMutation, ctx.files, and API endpoints" do
    test "runs actions with network policy, SSRF protection, ctx.runMutation, and ctx.files.storeFromUrl",
         ctx do
      functions_src = """
      export const listRecipes = appQuery({
        handler: async (ctx) => {
          return ctx.db.query("recipes").collect();
        },
      });

      export const saveRecipe = internalMutation({
        args: { title: v.string(), coverId: v.optional(v.string()) },
        handler: async (ctx, args) => {
          const id = await ctx.db.insert("recipes", {
            Name: args.title,
            Cover: args.coverId ?? "",
          });
          return { id };
        },
      });

      export const queryTriesFetch = appQuery({
        handler: async () => {
          await fetch("https://recipes.example/1");
          return "nope";
        },
      });

      export const importRecipe = appAction({
        args: { url: v.string() },
        handler: async (ctx, args) => {
          const res = await fetch(args.url, { headers: { "X-Test": "1" } });
          if (!res.ok) throw new Error("fetch failed " + res.status);
          const data = await res.json();
          const stored = await ctx.files.storeFromUrl(data.imageUrl, { filename: "cover.png" });
          const saved = await ctx.runMutation("saveRecipe", {
            title: data.title,
            coverId: stored.id,
          });
          const all = await ctx.runQuery("listRecipes", {});
          return {
            id: saved.id,
            title: data.title,
            coverId: stored.id,
            coverType: stored.contentType,
            totalCount: all.length,
            callerEmail: ctx.auth ? ctx.auth.email : null,
          };
        },
      });

      export const internalPing = internalAction({
        handler: async () => ({ pong: true }),
      });

      export const publicEcho = publicAction({
        args: { msg: v.string() },
        handler: async (_ctx, args) => ({ echo: args.msg }),
      });
      """

      {:ok, _dep, _schema} =
        Apps.deploy!(ctx.owner, ctx.app_block, %{
          "source" => "cli",
          "tables" => [
            %{
              "alias" => "recipes",
              "owned" => true,
              "name" => "Recipes",
              "fields" => [%{"name" => "Cover", "type" => "text"}]
            }
          ],
          "functions" => functions_src
        })

      # 1. fetch() inside a query is always rejected.
      assert {:error, err} = Functions.query(ctx.owner, ctx.app_block.id, "queryTriesFetch", %{})
      assert err =~ "only available inside actions"

      # 2. Visibility enforcement: app UI cannot call internalAction.
      assert :forbidden = Functions.action(ctx.owner, ctx.app_block.id, "internalPing", %{})

      # 3. With default network_mode: "off", action fetch() is blocked.
      Application.put_env(:backend, :action_http_resolver, fn
        "recipes.example" -> [{93, 184, 216, 34}]
        "cdn.recipes.example" -> [{93, 184, 216, 35}]
        "internal.local" -> [{127, 0, 0, 1}]
        _ -> []
      end)

      Application.put_env(:backend, :action_http_adapter, fn req ->
        assert is_tuple(req.pinned_ip)
        assert is_binary(req.hostname)

        case req.url do
          "https://recipes.example/pasta" ->
            {:ok,
             %{
               status: 200,
               headers: [{"content-type", "application/json"}],
               body:
                 Jason.encode!(%{
                   title: "Cacio e Pepe",
                   imageUrl: "https://cdn.recipes.example/pasta.png"
                 })
             }}

          "https://cdn.recipes.example/pasta.png" ->
            {:ok,
             %{
               status: 200,
               headers: [{"content-type", "image/png"}],
               body: @tiny_png
             }}

          "https://recipes.example/redirect-private" ->
            {:ok,
             %{
               status: 302,
               headers: [{"location", "http://internal.local/admin"}],
               body: ""
             }}

          _ ->
            {:ok, %{status: 404, headers: [], body: "not found"}}
        end
      end)

      assert {:error, off_err} =
               Functions.action(ctx.owner, ctx.app_block.id, "importRecipe", %{
                 "url" => "https://recipes.example/pasta"
               })

      assert off_err =~ "Outbound network access is disabled"

      # 4. Update settings via PATCH /api/apps/:id/settings to allowlist + allowExternalImages.
      settings_resp =
        ctx.auth_conn
        |> patch("/api/apps/#{ctx.app_block.id}/settings", %{
          "networkMode" => "allowlist",
          "allowedOrigins" => ["https://recipes.example", "https://*.recipes.example"],
          "allowExternalImages" => true
        })
        |> json_response(200)

      assert settings_resp["settings"] == %{
               "networkMode" => "allowlist",
               "allowedOrigins" => ["https://recipes.example", "https://*.recipes.example"],
               "allowExternalImages" => true,
               "deploymentRetentionCount" => nil
             }

      # Dashboard show and describe reflect the updated settings.
      dash =
        ctx.auth_conn
        |> get("/api/apps/#{ctx.app_block.id}")
        |> json_response(200)

      assert dash["settings"]["allowExternalImages"] == true
      assert Enum.any?(dash["schema"]["functions"], &(&1["name"] == "importRecipe" and &1["kind"] == "action"))

      {:ok, desc} = Apps.describe(ctx.owner, ctx.app_block.id)
      assert desc.allowExternalImages == true

      # 5. Action now succeeds end-to-end: fetches JSON, stores PNG in workspace Files, runs internalMutation & query.
      assert {:ok, imported} =
               Functions.action(ctx.owner, ctx.app_block.id, "importRecipe", %{
                 "url" => "https://recipes.example/pasta"
               })

      assert imported["title"] == "Cacio e Pepe"
      assert imported["coverType"] == "image/png"
      assert imported["totalCount"] == 1
      assert imported["callerEmail"] == ctx.owner.email

      # 6. App viewer can read the stored cover image via GET /api/files/:id.
      img_conn = get(ctx.auth_conn, "/api/files/#{imported["coverId"]}")
      assert img_conn.status == 200
      assert img_conn.resp_body == @tiny_png

      # 7. Redirect to a private IP is blocked by SSRF check!
      assert {:error, ssrf_err} =
               Functions.action(ctx.owner, ctx.app_block.id, "importRecipe", %{
                 "url" => "https://recipes.example/redirect-private"
               })

      assert ssrf_err =~ "Blocked request to private"

      # 8. Dashboard /api/apps/:id/run and external server key /api/app/v1/:id/action both work.
      run_resp =
        ctx.auth_conn
        |> post("/api/apps/#{ctx.app_block.id}/run", %{
          "name" => "publicEcho",
          "kind" => "action",
          "args" => %{"msg" => "hi"}
        })
        |> json_response(200)

      assert run_resp["result"] == %{"echo" => "hi"}

      key_resp =
        ctx.auth_conn
        |> post("/api/apps/#{ctx.app_block.id}/keys", %{"name" => "Srv", "kind" => "server"})
        |> json_response(200)

      server_conn = put_req_header(build_conn(), "authorization", "Bearer #{key_resp["token"]}")

      ext_resp =
        server_conn
        |> post("/api/app/v1/#{ctx.app_block.id}/action", %{"name" => "internalPing", "args" => %{}})
        |> json_response(200)

      assert ext_resp["result"] == %{"pong" => true}
    end

    test "Blocks.serialize strips server functions and UI HTML from synced :app blocks", ctx do
      {:ok, _dep, _schema} =
        Apps.deploy!(ctx.owner, ctx.app_block, %{
          "source" => "cli",
          "functions" => "export const secretHelper = internalQuery(() => 'super-secret');",
          "ui" => %{"main" => "<div>Huge UI Bundle</div>", "widget" => "<div>Widget</div>"}
        })

      reloaded = Backend.Repo.get!(Backend.Blocks.Block, ctx.app_block.id)
      serialized = Blocks.serialize(reloaded)

      refute Map.has_key?(serialized.properties, "functionsHash")
      refute Map.has_key?(serialized.properties, "uiHashes")
      refute Map.has_key?(serialized.properties, "functions")
      refute Map.has_key?(serialized.properties, "ui")
      refute Map.has_key?(serialized.properties, "html")
      assert serialized.properties["uiEntries"] == ["main", "widget"]
    end

    test "enforces action concurrency cap and wall-clock timeout without starving queries", ctx do
      orig_fn_cfg = Application.get_env(:backend, Backend.Functions, [])

      on_exit(fn ->
        Application.put_env(:backend, Backend.Functions, orig_fn_cfg)
      end)

      {:ok, _dep, _schema} =
        Apps.deploy!(ctx.owner, ctx.app_block, %{
          "source" => "cli",
          "functions" => """
          export const fastQuery = appQuery(() => ({ ok: true }));
          export const slowFetch = appAction(async () => {
            const res = await fetch("https://slow.example/wait");
            return { status: res.status };
          });
          """
        })

      Apps.update_settings!(ctx.owner, ctx.app_block, %{
        "networkMode" => "unrestricted"
      })

      Application.put_env(:backend, :action_http_resolver, fn
        "slow.example" -> [{93, 184, 216, 34}]
        _ -> []
      end)

      # 1. Concurrency cap of 1: a second action is refused once it waited, while queries still
      # succeed.
      parent = self()

      Application.put_env(:backend, :action_http_adapter, fn _req ->
        send(parent, {:entered_fetch, self()})

        receive do
          :release -> {:ok, %{status: 200, headers: [], body: "ok"}}
        after
          5_000 -> {:ok, %{status: 200, headers: [], body: "ok"}}
        end
      end)

      Application.put_env(
        :backend,
        Backend.Functions,
        Keyword.merge(orig_fn_cfg, max_actions_per_workspace: 1, action_wait_ms: 50)
      )

      first =
        Task.async(fn ->
          Functions.action(ctx.owner, ctx.app_block.id, "slowFetch", %{})
        end)

      assert_receive {:entered_fetch, fetch_pid}, 2_000

      assert {:error, busy_msg} = Functions.action(ctx.owner, ctx.app_block.id, "slowFetch", %{})
      assert busy_msg =~ "Too many concurrent actions"

      # Queries are never starved while actions are busy.
      assert {:ok, %{"ok" => true}, _read} =
               Functions.query(ctx.owner, ctx.app_block.id, "fastQuery", %{})

      # One that may wait longer runs when the first ends.
      Application.put_env(
        :backend,
        Backend.Functions,
        Keyword.merge(orig_fn_cfg, max_actions_per_workspace: 1, action_wait_ms: 5_000)
      )

      second =
        Task.async(fn ->
          Functions.action(ctx.owner, ctx.app_block.id, "slowFetch", %{})
        end)

      refute_receive {:entered_fetch, _pid}, 200
      send(fetch_pid, :release)
      assert {:ok, %{"status" => 200}} = Task.await(first, 5_000)

      assert_receive {:entered_fetch, second_pid}, 2_000
      send(second_pid, :release)
      assert {:ok, %{"status" => 200}} = Task.await(second, 5_000)

      # 2. Overall wall-clock timeout cancels hung action and leaves the pool healthy.
      Application.put_env(:backend, :action_http_adapter, fn _req ->
        Process.sleep(500)
        {:ok, %{status: 200, headers: [], body: "late"}}
      end)

      Application.put_env(
        :backend,
        Backend.Functions,
        orig_fn_cfg
        |> Keyword.put(:max_actions_per_workspace, 4)
        |> Keyword.put(:action_wall_timeout_ms, 120)
      )

      assert {:error, timeout_msg} =
               Functions.action(ctx.owner, ctx.app_block.id, "slowFetch", %{})

      assert timeout_msg =~ "timed out"
    end

    test "runs fetches made together at the same time, and the rest in order", ctx do
      {:ok, _dep, _schema} =
        Apps.deploy!(ctx.owner, ctx.app_block, %{
          "source" => "cli",
          "functions" => """
          export const ping = internalQuery(() => "pong");
          export const together = appAction({
            args: { count: v.number() },
            handler: async (_ctx, { count }) => {
              const urls = Array.from({ length: count }, (_, i) => `https://api.example/${i}`);
              const settled = await Promise.allSettled(urls.map((url) => fetch(url).then((res) => res.text())));
              return settled.map((one) => one.value ?? one.reason.message);
            },
          });
          export const mixed = appAction(async (ctx) => {
            const [a, pong, b] = await Promise.all([
              fetch("https://api.example/a").then((res) => res.text()),
              ctx.runQuery("ping", {}),
              fetch("https://api.example/b").then((res) => res.text()),
            ]);
            return [a, pong, b];
          });
          export const oneByOne = appAction(async () => {
            const first = await fetch("https://api.example/first").then((res) => res.text());
            return [first, await fetch("https://api.example/second").then((res) => res.text())];
          });
          export const inMutation = appMutation(async () => {
            await fetch("https://api.example/mutation");
          });
          """
        })

      Apps.update_settings!(ctx.owner, ctx.app_block, %{"networkMode" => "unrestricted"})
      Application.put_env(:backend, :action_http_resolver, fn _ -> [{93, 184, 216, 34}] end)
      parent = self()

      # Each waits until the test lets it answer with its path.
      Application.put_env(:backend, :action_http_adapter, fn req ->
        "/" <> path = URI.parse(req.url).path
        send(parent, {:fetching, path, self()})

        receive do
          :answer -> {:ok, %{status: 200, headers: [], body: path}}
          :fail -> {:error, "failed #{path}"}
        after
          5_000 -> {:error, "never answered"}
        end
      end)

      run = fn name, args ->
        Task.async(fn -> Functions.action(ctx.owner, ctx.app_block.id, name, args) end)
      end

      fetching = fn ->
        assert_receive {:fetching, path, pid}, 2_000
        {path, pid}
      end

      # Eight at once, answered out of order; the next starts when one ends. One that fails
      # leaves the others.
      together = run.("together", %{"count" => 10})
      eight = for _ <- 1..8, do: fetching.()
      assert eight |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.map(0..7, &to_string/1)
      refute_receive {:fetching, _path, _pid}, 100

      for {path, pid} <- Enum.reverse(eight),
          do: send(pid, if(path == "3", do: :fail, else: :answer))

      for _ <- 1..2, do: send(elem(fetching.(), 1), :answer)

      assert Task.await(together) ==
               {:ok, ["0", "1", "2", "failed 3", "4", "5", "6", "7", "8", "9"]}

      # Those over the limit are refused, whatever became of the ones before.
      many = run.("together", %{"count" => 34})
      for _ <- 1..32, do: send(elem(fetching.(), 1), :answer)
      assert {:ok, results} = Task.await(many)
      assert Enum.take(results, 32) == Enum.map(0..31, &to_string/1)
      assert [refused, refused] = Enum.drop(results, 32)
      assert refused =~ "limit of 32 fetch calls"

      # A call in between keeps its place.
      mixed = run.("mixed", %{})
      {"a", a} = fetching.()
      refute_receive {:fetching, _path, _pid}, 100
      send(a, :answer)
      {"b", b} = fetching.()
      send(b, :answer)
      assert Task.await(mixed) == {:ok, ["a", "pong", "b"]}

      # Awaited one after the other, they're made so.
      one_by_one = run.("oneByOne", %{})
      {"first", first} = fetching.()
      refute_receive {:fetching, _path, _pid}, 100
      send(first, :answer)
      {"second", second} = fetching.()
      send(second, :answer)
      assert Task.await(one_by_one) == {:ok, ["first", "second"]}

      # A mutation may run more than once until it commits, so it makes none.
      assert {:error, message} =
               Functions.mutate(ctx.owner, ctx.app_block.id, "inMutation", %{}, nil)

      assert message =~ "only available inside actions"
      refute_received {:fetching, _path, _pid}
    end
  end
end
