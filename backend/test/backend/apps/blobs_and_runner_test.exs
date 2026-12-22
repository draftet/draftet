defmodule Backend.Apps.BlobsAndRunnerTest do
  use Backend.DataCase, async: false

  alias Backend.{Accounts, Apps, Blocks, Functions}
  alias Backend.Apps.Blobs
  alias Backend.Files.Storage
  alias Backend.Files.Storage.S3
  alias Backend.Functions.{Runner, Runners}

  setup do
    {:ok, {owner, workspace, _identity, root}} =
      Accounts.register_workspace(%{
        name: "Blob Owner",
        email: "blob-owner-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "BlobTest"
      })

    app_block = Blocks.create_child!(root, owner, %{type: :app, text: "Blob App"})
    {:ok, owner: owner, workspace: workspace, root: root, app_block: app_block}
  end

  test "deployments store workspace-scoped blobs, deduplicate within workspace, and GC unreferenced blobs",
       ctx do
    fn_v1 = "export const hello = appQuery(() => 'v1');"
    ui_shared = "<div>shared ui</div>"

    {:ok, d1, _} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{
        "functions" => fn_v1,
        "ui" => %{"main" => ui_shared}
      })

    assert Blobs.valid_hash?(d1.functions_blob_hash)
    assert d1.functions_bytes == byte_size(fn_v1)
    assert Blobs.valid_hash?(d1.ui_blob_hashes["main"])
    assert d1.ui_bytes == byte_size(ui_shared)

    fresh_block = Blocks.get_block!(ctx.app_block.id)
    refute Map.has_key?(fresh_block.properties, "functions")
    refute Map.has_key?(fresh_block.properties, "ui")
    assert fresh_block.properties["functionsHash"] == d1.functions_blob_hash
    assert fresh_block.properties["uiHashes"] == d1.ui_blob_hashes
    assert Apps.ui_entries(fresh_block) == %{"main" => ui_shared}
    assert {:ok, "v1", _} = Functions.query(ctx.owner, ctx.app_block.id, "hello", %{})

    # Deploy v2 changing functions while keeping identical UI -> UI blob is deduplicated.
    fn_v2 = "export const hello = appQuery(() => 'v2');"

    {:ok, d2, _} =
      Apps.deploy!(ctx.owner, fresh_block, %{
        "functions" => fn_v2,
        "ui" => %{"main" => ui_shared}
      })

    assert d2.functions_blob_hash != d1.functions_blob_hash
    assert d2.ui_blob_hashes["main"] == d1.ui_blob_hashes["main"]
    assert {:ok, "v2", _} = Functions.query(ctx.owner, ctx.app_block.id, "hello", %{})

    # Deleting d1 removes d1's unreferenced functions blob, but preserves the shared UI blob.
    assert :ok = Apps.delete_deployment!(ctx.owner, Blocks.get_block!(ctx.app_block.id), d1.id)

    assert {:error, :enoent} =
             Storage.fetch(Blobs.storage_key(ctx.workspace.id, d1.functions_blob_hash))

    assert {:ok, ^ui_shared} =
             Storage.fetch(Blobs.storage_key(ctx.workspace.id, d2.ui_blob_hashes["main"]))

    assert {:ok, ^fn_v2} =
             Storage.fetch(Blobs.storage_key(ctx.workspace.id, d2.functions_blob_hash))

    # Deploy v3 and roll back to v2 directly by copying hashes (no re-upload).
    {:ok, _d3, _} =
      Apps.deploy!(ctx.owner, Blocks.get_block!(ctx.app_block.id), %{
        "functions" => "export const hello = appQuery(() => 'v3');",
        "ui" => %{"main" => "<div>v3 ui</div>"}
      })

    assert {:ok, "v3", _} = Functions.query(ctx.owner, ctx.app_block.id, "hello", %{})

    {:ok, d4_rollback, _} =
      Apps.rollback!(ctx.owner, Blocks.get_block!(ctx.app_block.id), d2.id)

    assert d4_rollback.functions_blob_hash == d2.functions_blob_hash
    assert {:ok, "v2", _} = Functions.query(ctx.owner, ctx.app_block.id, "hello", %{})

    listed = Apps.list_deployments(ctx.app_block.id)
    v2_row = Enum.find(listed, &(&1.id == d2.id))
    assert v2_row.uiEntries == ["main"]
    assert v2_row.byteSize >= byte_size(fn_v2) + byte_size(ui_shared)
  end

  test "C1: blobs are isolated per workspace and GC respects the grace window before sweeping orphans",
       ctx do
    {:ok, {owner2, ws2, _id2, root2}} =
      Accounts.register_workspace(%{
        name: "Other Owner",
        email: "blob-owner-2-#{System.unique_integer([:positive])}@example.local",
        password: "very-secure-password",
        workspace_name: "BlobTest2"
      })

    app2 = Blocks.create_child!(root2, owner2, %{type: :app, text: "Other App"})
    shared_src = "export const hi = appQuery(() => 'same-template');"

    {:ok, d_ws1, _} = Apps.deploy!(ctx.owner, ctx.app_block, %{"functions" => shared_src})
    {:ok, d_ws2, _} = Apps.deploy!(owner2, app2, %{"functions" => shared_src})
    assert d_ws1.functions_blob_hash == d_ws2.functions_blob_hash

    # Workspace 1 deploys a new version and deletes its old deployment -> Workspace 2's blob is untouched.
    {:ok, _d_ws1_v2, _} =
      Apps.deploy!(ctx.owner, Blocks.get_block!(ctx.app_block.id), %{
        "functions" => "export const hi = appQuery(() => 'changed');"
      })

    assert :ok = Apps.delete_deployment!(ctx.owner, Blocks.get_block!(ctx.app_block.id), d_ws1.id)

    assert {:error, :enoent} =
             Storage.fetch(Blobs.storage_key(ctx.workspace.id, d_ws1.functions_blob_hash))

    assert {:ok, ^shared_src} =
             Storage.fetch(Blobs.storage_key(ws2.id, d_ws2.functions_blob_hash))

    # In-flight blob written within the grace period is NOT deleted by GC, then swept once eligible.
    orphan_src = "export const temp = appQuery(() => 'in-flight-#{System.unique_integer([:positive])}');"
    {orphan_hash, _} = Blobs.put_blob!(ctx.workspace.id, orphan_src)

    assert :ok = Blobs.delete_unreferenced_blobs!(ctx.workspace.id, [orphan_hash], grace_seconds: 300)
    assert {:ok, ^orphan_src} = Storage.fetch(Blobs.storage_key(ctx.workspace.id, orphan_hash))

    stats = Blobs.sweep_orphans(grace_seconds: 0)
    assert stats.deleted >= 1
    assert {:error, :enoent} = Storage.fetch(Blobs.storage_key(ctx.workspace.id, orphan_hash))
  end

  test "H1: missing blobs fail loudly on rollback/describe and partial UI deploys preserve functionsHash",
       ctx do
    fn_src = "export const ping = appQuery(() => 'pong');"
    ui_v1 = "<div>ui v1</div>"

    {:ok, d1, _} =
      Apps.deploy!(ctx.owner, ctx.app_block, %{"functions" => fn_src, "ui" => %{"main" => ui_v1}})

    # Deploy v2 so d1 is historical, then simulate a lost blob for d1's UI.
    {:ok, _d2, _} =
      Apps.deploy!(ctx.owner, Blocks.get_block!(ctx.app_block.id), %{
        "ui" => %{"main" => "<div>ui v2</div>"}
      })

    # Partial UI-only deploy carried forward d1's functionsHash and exported_functions intact.
    fresh = Blocks.get_block!(ctx.app_block.id)
    assert fresh.properties["functionsHash"] == d1.functions_blob_hash
    assert {:ok, "pong", _} = Functions.query(ctx.owner, ctx.app_block.id, "ping", %{})

    # Remove d1's UI blob and evict cache -> rollback to d1 must refuse rather than deploy empty.
    :ok = Storage.delete(Blobs.storage_key(ctx.workspace.id, d1.ui_blob_hashes["main"]))
    :ets.delete(:backend_app_blobs, {ctx.workspace.id, d1.ui_blob_hashes["main"]})

    assert_raise ArgumentError, ~r/cannot be restored/i, fn ->
      Apps.rollback!(ctx.owner, Blocks.get_block!(ctx.app_block.id), d1.id)
    end

    # Missing live UI blob returns an error on describe instead of silently returning %{}.
    live_ui_hash = fresh.properties["uiHashes"]["main"]
    :ok = Storage.delete(Blobs.storage_key(ctx.workspace.id, live_ui_hash))
    :ets.delete(:backend_app_blobs, {ctx.workspace.id, live_ui_hash})

    assert {:error, "App UI bundle is temporarily unavailable"} =
             Apps.describe(ctx.owner, ctx.app_block.id)
  end

  test "H2: missing blob during query fails closed and does not poison the analysis cache", ctx do
    fn_src = "export const secret = internalQuery(() => 'top-secret-#{System.unique_integer([:positive])}');"
    hash = Blobs.sha256_hex(fn_src)

    # Point an app at a hash whose blob is temporarily missing in storage (never warmed in runner).
    missing_app =
      Blocks.create_child!(ctx.root, ctx.owner, %{
        type: :app,
        text: "Transient Outage App",
        properties: %{"functionsHash" => hash, "uiHashes" => %{}, "tables" => []}
      })

    # Visibility check must fail closed with an error and NOT cache the transient failure.
    assert {:error, err} = Functions.query(ctx.owner, missing_app.id, "secret", %{})
    assert err =~ "Bundle unavailable"
    assert :ets.lookup(:backend_function_analyses, hash) == []

    # Once storage recovers, analysis succeeds and internal visibility is enforced.
    {^hash, _} = Blobs.put_blob!(ctx.workspace.id, fn_src)
    assert :forbidden = Functions.query(ctx.owner, missing_app.id, "secret", %{})
    assert [{^hash, {:ok, %{"secret" => %{"visibility" => "internal"}}}}] =
             :ets.lookup(:backend_function_analyses, hash)
  end

  test "H3 & H4: excluding all nodes returns immediately and DNS errors return {:error, _}" do
    healthy = Runners.healthy_nodes()
    assert healthy != []

    t0 = System.monotonic_time(:millisecond)

    assert {:error, :no_alternate_runner} =
             Runners.with_runner("ws-test", "app-test", healthy, fn _runner -> :should_not_run end)

    elapsed_ms = System.monotonic_time(:millisecond) - t0
    assert elapsed_ms < 2_000

    assert {:error, _reason} = Runners.resolve_dns_endpoints("nonexistent.invalid", 9090)
  end

  test "S3 SigV4 matches AWS reference signature vector, supports session_token, and validates auto region" do
    # Official AWS SigV4 GetObject reference test vector:
    # https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html
    aws_cfg = %{
      bucket: "examplebucket",
      region: "us-east-1",
      endpoint: "https://s3.amazonaws.com",
      access_key_id: "AKIAIOSFODNN7EXAMPLE",
      secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
      path_style: false
    }

    now = ~U[2013-05-24 00:00:00Z]
    {url, headers} = S3.build_signed_request(:get, "test.txt", "", aws_cfg, now)
    assert url == "https://examplebucket.s3.amazonaws.com/test.txt"
    hmap = Map.new(headers)
    assert hmap["host"] == "examplebucket.s3.amazonaws.com"
    assert hmap["x-amz-date"] == "20130524T000000Z"

    assert hmap["x-amz-content-sha256"] ==
             "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    assert hmap["authorization"] ==
             "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=df548e2ce037944d03f3e68682813b093763996d597cf890ca3d9037fd231eb4"

    # Verify session token is included in signed headers when configured.
    {_, tok_headers} =
      S3.build_signed_request(:put, "a/b", "hello", Map.put(aws_cfg, :session_token, "tok-123"), now)

    tok_map = Map.new(tok_headers)
    assert tok_map["x-amz-security-token"] == "tok-123"
    assert tok_map["authorization"] =~ "SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token"

    # Region "auto" without explicit endpoint must raise instead of hitting s3.auto.amazonaws.com.
    assert_raise ArgumentError, ~r/S3_ENDPOINT is required/, fn ->
      S3.s3_config(
        bucket: "b",
        region: "auto",
        access_key_id: "k",
        secret_access_key: "s"
      )
    end
  end

  test "Rendezvous hashing is deterministic and moves only ~1/k keys when a runner node dies" do
    nodes = ["tcp://10.0.0.1:9090", "tcp://10.0.0.2:9090", "tcp://10.0.0.3:9090", "tcp://10.0.0.4:9090"]
    survivors = List.delete(nodes, "tcp://10.0.0.2:9090")

    apps = for i <- 1..200, do: "app-#{i}"

    assert Runners.rank_nodes(nodes, "app-42") == Runners.rank_nodes(nodes, "app-42")

    for app <- apps do
      before_rank = Runners.rank_nodes(nodes, app)
      after_rank = Runners.rank_nodes(survivors, app)

      if hd(before_rank) == "tcp://10.0.0.2:9090" do
        assert hd(after_rank) == Enum.at(before_rank, 1)
      else
        assert hd(after_rank) == hd(before_rank)
      end
    end

    assert Runners.parse_endpoint("unix:///tmp/r.sock") == {:unix, "/tmp/r.sock"}
    assert Runners.parse_endpoint("tcp://127.0.0.1:9090") == {:tcp, "127.0.0.1", 9090}
  end

  test "standalone TCP function-runner enforces auth, pre-auth cap, watchdog isolation, M4 serialization safety, and warm cache hits" do
    bin = Application.fetch_env!(:backend, Backend.Functions)[:runner]
    assert File.exists?(bin), "function-runner binary must be built at #{bin}"

    # H5: refuse non-loopback TCP listen without --token.
    {_out, status} =
      System.cmd(bin, ["--listen", "0.0.0.0:0"], stderr_to_stdout: true)

    assert status != 0

    {:ok, probe} = :gen_tcp.listen(0, [:binary, {:ip, {127, 0, 0, 1}}])
    {:ok, port_num} = :inet.port(probe)
    :gen_tcp.close(probe)

    secret = "runner-test-secret-#{System.unique_integer([:positive])}"

    runner_port =
      Port.open({:spawn_executable, bin}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args,
         [
           "--listen",
           "127.0.0.1:#{port_num}",
           "--workers",
           "1",
           "--token",
           secret,
           "--exit-on-stdin-eof"
         ]},
        {:env, []}
      ])

    on_exit(fn ->
      try do
        Port.close(runner_port)
      catch
        _, _ -> :ok
      end
    end)

    Enum.reduce_while(1..40, nil, fn _, _ ->
      case :gen_tcp.connect({127, 0, 0, 1}, port_num, [:binary], 100) do
        {:ok, s} ->
          :gen_tcp.close(s)
          {:halt, :ok}

        _ ->
          Process.sleep(50)
          {:cont, nil}
      end
    end)

    {:ok, conn_pid} =
      Runner.start_link(
        id: "tcp://127.0.0.1:#{port_num}",
        endpoint: {:tcp, "127.0.0.1", port_num},
        token: secret,
        pool: self()
      )

    on_exit(fn -> if Process.alive?(conn_pid), do: GenServer.stop(conn_pid) end)

    assert_receive {:"$gen_cast", {:node_up, _, ^conn_pid, 1}}, 3_000

    source = """
    export const add = appQuery((_ctx, { a, b }) => a + b);
    export const spin = appQuery(() => { while (true) {} });
    """

    hash = Blobs.sha256_hex(source)
    counter = :counters.new(1, [])

    fetch_bundle = fn h ->
      assert h == hash
      :counters.add(counter, 1, 1)
      {:ok, source}
    end

    msg = %{
      type: "run",
      hash: hash,
      tenantId: "tenant-a",
      name: "add",
      kind: "query",
      args: %{"a" => 20, "b" => 22},
      allowedVisibilities: ["public", "app", "internal"],
      auth: nil,
      now: 1_700_000_000_000,
      seed: 7
    }

    # 1st call: cache miss -> fetches bundle once, compiles & caches V8 bytecode.
    assert {:ok, %{"type" => "done", "result" => 42}, nil} =
             Runner.call(conn_pid, msg, fn _c, s -> {[], s} end, nil, fetch_bundle: fetch_bundle)

    assert :counters.get(counter, 1) == 1

    # 2nd call (same hash, same tenant): warm V8 code cache hit -> ZERO bundle fetches!
    assert {:ok, %{"type" => "done", "result" => 99}, nil} =
             Runner.call(
               conn_pid,
               %{msg | args: %{"a" => 50, "b" => 49}},
               fn _c, s -> {[], s} end,
               nil,
               fetch_bundle: fetch_bundle
             )

    assert :counters.get(counter, 1) == 1

    # 3rd call (different tenant): still uses cached bundle without refetching.
    assert {:ok, %{"type" => "done", "result" => 7}, nil} =
             Runner.call(
               conn_pid,
               %{msg | tenantId: "tenant-b", args: %{"a" => 3, "b" => 4}},
               fn _c, s -> {[], s} end,
               nil,
               fetch_bundle: fetch_bundle
             )

    assert :counters.get(counter, 1) == 1

    # M4: non-JSON-encodable payload fails only that call and does NOT crash/disconnect the shared Runner!
    assert {:error, "Failed to serialize runner payload", nil} =
             Runner.call(conn_pid, %{msg | args: {:unencodable}}, fn _c, s -> {[], s} end, nil)

    assert Process.alive?(conn_pid)

    # H6: CPU watchdog timeout must NOT leak termination into the next job for the same tenant!
    assert {:error, "The function ran too long", nil} =
             Runner.call(
               conn_pid,
               %{msg | name: "spin", args: %{}},
               fn _c, s -> {[], s} end,
               nil,
               fetch_bundle: fetch_bundle
             )

    assert {:ok, %{"type" => "done", "result" => 11}, nil} =
             Runner.call(
               conn_pid,
               %{msg | args: %{"a" => 5, "b" => 6}},
               fn _c, s -> {[], s} end,
               nil,
               fetch_bundle: fetch_bundle
             )

    # H5: oversized pre-auth frame (> 4 KiB) closes connection immediately without allocating 64 MiB.
    {:ok, dos_sock} = :gen_tcp.connect({127, 0, 0, 1}, port_num, [:binary, {:active, false}], 1_000)
    :ok = :gen_tcp.send(dos_sock, <<100_000::big-unsigned-integer-size(32)>>)
    assert {:error, :closed} = :gen_tcp.recv(dos_sock, 0, 1_000)
    :gen_tcp.close(dos_sock)

    # Wrong token is rejected during handshake.
    {:ok, bad_sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port_num, [:binary, {:packet, 4}, {:active, false}], 1_000)

    :ok = :gen_tcp.send(bad_sock, Jason.encode!(%{type: "hello", token: "wrong-secret"}))
    {:ok, resp} = :gen_tcp.recv(bad_sock, 0, 1_000)
    assert Jason.decode!(resp) == %{"type" => "error", "message" => "unauthorized"}
    :gen_tcp.close(bad_sock)
  end
end
