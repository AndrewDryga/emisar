defmodule Emisar.Catalog.PublishedRegistry.CacheTest do
  # The installed snapshot lives in a global `:persistent_term`, so the refresh
  # tests below swap it for a synthetic catalog and restore it afterwards.
  use Emisar.DataCase, async: false
  alias Emisar.{Audit, Catalog, Fixtures, Repo}
  alias Emisar.Catalog.PublishedRegistry.Cache

  @catalog_url "https://registry.emisar.dev/v1/catalog.json"

  # Parsing the bundled catalog costs about a second, so the refresh tests boot
  # once and each swaps (and restores) the global snapshot from there.
  setup_all do
    %{boot: Cache.boot_state()}
  end

  defp catalog_json(id, opts \\ []) do
    Jason.encode!(catalog_document(id, opts))
  end

  defp catalog_document(id, opts) do
    tarball_url =
      Keyword.get(
        opts,
        :tarball_url,
        "https://registry.emisar.dev/v1/#{id}.tar.gz"
      )

    %{
      "schema_version" => 1,
      "packs" => [
        %{
          "id" => id,
          "name" => "#{id} ops",
          "version" => Keyword.get(opts, :version, "0.1.0"),
          "description" => "",
          "vendor" => "emisar",
          "homepage" => "https://github.com/andrewdryga/emisar",
          "source_url" => "https://github.com/andrewdryga/emisar/tree/main/packs/#{id}",
          "content_hash" => "sha256:#{String.duplicate("b", 64)}",
          "tarball_url" => tarball_url,
          "previous_versions" => Keyword.get(opts, :previous_versions, []),
          "retired_below" => Keyword.get(opts, :retired_below),
          "requires" => %{"os" => [], "binaries" => []},
          "detect" => %{"binaries" => [], "processes" => [], "ports" => []},
          "actions" => Keyword.get(opts, :actions, [])
        }
      ]
    }
  end

  describe "evaluate/2" do
    test "a validated fetch under the registry base replaces the catalog" do
      assert {:ok, %{packs: [pack], trust: trust}} =
               Cache.evaluate({:ok, catalog_json("redis")}, @catalog_url)

      assert pack.id == "redis"
      assert trust.current_versions == %{"redis" => "0.1.0"}
    end

    test "a fetch failure keeps the last-good catalog" do
      assert {:keep, message} = Cache.evaluate({:error, :timeout}, @catalog_url)
      assert message =~ "fetch failed"
    end

    test "a malformed published catalog keeps the last-good catalog" do
      assert {:keep, message} = Cache.evaluate({:ok, "{garbage"}, @catalog_url)
      assert message =~ "rejected published catalog"
    end

    test "a valid but empty published catalog keeps the last-good catalog" do
      empty = Jason.encode!(%{"schema_version" => 1, "packs" => []})
      assert {:keep, message} = Cache.evaluate({:ok, empty}, @catalog_url)
      assert message =~ "no packs"
    end

    test "an off-base tarball_url is rejected on the remote path" do
      off_base = catalog_json("redis", tarball_url: "https://evil.example.com/redis.tar.gz")
      assert {:keep, message} = Cache.evaluate({:ok, off_base}, @catalog_url)
      assert message =~ "not under the registry base"
    end

    test "an off-base tarball_url in previous_versions is rejected" do
      previous = [
        %{
          "version" => "0.0.9",
          "content_hash" => "sha256:#{String.duplicate("c", 64)}",
          "tarball_url" => "https://evil.example.com/redis-old.tar.gz"
        }
      ]

      catalog = catalog_json("redis", previous_versions: previous)
      assert {:keep, message} = Cache.evaluate({:ok, catalog}, @catalog_url)
      assert message =~ "not under the registry base"
    end

    test "a self-host catalog_url override pins tarballs to that base" do
      self_host_url = "https://packs.acme.internal/registry/catalog.json"

      under_base =
        catalog_json("redis", tarball_url: "https://packs.acme.internal/registry/redis.tar.gz")

      assert {:ok, %{packs: [pack]}} = Cache.evaluate({:ok, under_base}, self_host_url)
      assert pack.id == "redis"

      # Our canonical registry.emisar.dev URL is off-base for a self-hoster —
      # the pin follows the configured catalog_url, not a hardcoded base.
      off_base = catalog_json("redis", tarball_url: "https://registry.emisar.dev/v1/redis.tar.gz")

      assert {:keep, message} = Cache.evaluate({:ok, off_base}, self_host_url)
      assert message =~ "not under the registry base"
    end
  end

  describe "boot_state/0" do
    test "a registry that never answers holds what boot installed" do
      test_pid = self()

      put = fn snapshot ->
        send(test_pid, :installed)
        Cache.install_snapshot(snapshot)
      end

      boot = %{Cache.boot_state() | url: @catalog_url, put: put}
      kept = Cache.refresh(boot, {:error, :nxdomain})

      refute_received :installed
      assert kept.source == :bundled
      assert kept.checked_at == nil
      assert kept.loaded_at == boot.loaded_at
      assert Cache.current() != []
    end

    test "a restart onto an installed snapshot keeps it, watermarks and all" do
      installed = Cache.snapshot()
      on_exit(fn -> Cache.install_snapshot(installed) end)

      retired = catalog_json("redis", version: "0.3.0", retired_below: "0.2.0")
      {:ok, remote} = Cache.evaluate({:ok, retired}, @catalog_url)
      Cache.install_snapshot(remote)

      test_pid = self()

      put = fn snapshot ->
        send(test_pid, :installed)
        Cache.install_snapshot(snapshot)
      end

      state = %{Cache.boot_state() | url: @catalog_url, put: put}

      assert state.source == :remote
      assert state.checked_at == nil
      # No digest: the preserved snapshot came from bytes this process never
      # saw, so the next body must be parsed and compared, not byte-matched.
      assert state.digest == nil
      assert Cache.trust_snapshot().retired_below == %{"redis" => "0.2.0"}

      kept = Cache.refresh(state, {:error, :nxdomain})

      refute_received :installed
      assert kept.checked_at == nil
      assert Cache.trust_snapshot().retired_below == %{"redis" => "0.2.0"}
    end
  end

  defp seed_registry(%{boot: boot}) do
    installed = Cache.snapshot()
    on_exit(fn -> Cache.install_snapshot(installed) end)

    test_pid = self()

    put = fn snapshot ->
      send(test_pid, :installed)
      Cache.install_snapshot(snapshot)
    end

    # Seed from a synthetic catalog so each test judges swaps and watermarks
    # against a known baseline rather than the real bundled one.
    state = %{boot | url: @catalog_url, put: put}
    state = Cache.refresh(state, {:ok, catalog_json("redis")})
    assert_received :installed

    %{state: state}
  end

  describe "reconcile_published_packs/1" do
    setup :seed_registry

    test "a verified refresh reconciles only exact current advertisements without another heartbeat",
         %{state: state} do
      {_owner, account, subject} = Fixtures.Subjects.owner_subject()
      runner = Fixtures.Runners.create_runner(account_id: account.id)
      hash = "sha256:" <> String.duplicate("b", 64)
      id = "refresh-test"
      info = %{"version" => "0.1.0", "hash" => hash}
      action_id = id <> ".status"

      action = %{
        "id" => action_id,
        "title" => "Status",
        "summary" => "Read status",
        "description" => "Read the current status.",
        "kind" => "exec",
        "risk" => "low",
        "args" => []
      }

      payload = %{
        "packs" => %{id => info},
        "actions" => [Map.put(action, "pack_id", id)]
      }

      assert {:ok, _runner} = Catalog.observe_state(runner, payload)
      [pin] = Fixtures.Catalog.list_pack_versions(account.id)
      assert pin.trust_state == :pending

      # An identical pin in another account has no advertising runner.
      other = Fixtures.Accounts.create_account()

      stale =
        Fixtures.Catalog.create_observed_pack_version(
          account_id: other.id,
          pack_id: id,
          version: "0.1.0",
          pending_hash: hash
        )

      rejected =
        Cache.refresh(state, {:ok, catalog_json(id, tarball_url: "https://invalid.example/pack")})

      assert Repo.reload!(pin).trust_state == :pending
      body = catalog_json(id, actions: [action])
      loaded = Cache.refresh(rejected, {:ok, body})
      Cache.refresh(loaded, {:ok, body})

      assert %{
               hash: ^hash,
               trust_state: :trusted,
               trusted_manifest: %{"actions" => %{^action_id => %{"title" => "Status"}}}
             } =
               Repo.reload!(pin)

      assert Repo.reload!(stale).trust_state == :pending
      {:ok, events, _} = Audit.list_events(subject)
      assert [audit] = Enum.filter(events, &(&1.event_type == "pack_trust_baseline_reconciled"))
      assert audit.payload["runner_id"] == runner.id
    end

    test "a matching hash keeps explicit decisions, drift and mismatched descriptors intact",
         %{state: state} do
      id = "refresh-denials"
      hash = "sha256:" <> String.duplicate("b", 64)
      info = %{"version" => "0.1.0", "hash" => hash}
      payload = %{"packs" => %{id => info}, "actions" => []}

      {_owner, rejected_account, subject} = Fixtures.Subjects.owner_subject()
      rejected_runner = Fixtures.Runners.create_runner(account_id: rejected_account.id)
      assert {:ok, _runner} = Catalog.observe_state(rejected_runner, payload)
      [pending] = Fixtures.Catalog.list_pack_versions(rejected_account.id)
      assert {:ok, rejected} = Catalog.reject_pack_version(pending.id, subject)

      {_owner, drift_account, subject} = Fixtures.Subjects.owner_subject()
      drift_runner = Fixtures.Runners.create_runner(account_id: drift_account.id)

      older =
        put_in(payload, ["packs", id, "hash"], Fixtures.Catalog.pack_hash("operator-approved"))

      assert {:ok, _runner} = Catalog.observe_state(drift_runner, older)
      [original] = Fixtures.Catalog.list_pack_versions(drift_account.id)
      assert {:ok, trusted} = Catalog.trust_pack_version(original.id, subject)
      assert {:ok, _runner} = Catalog.observe_state(drift_runner, payload)

      mismatch_runner = Fixtures.Runners.create_runner()
      assert {:ok, _runner} = Catalog.observe_state(mismatch_runner, payload)
      [mismatch] = Fixtures.Catalog.list_pack_versions(mismatch_runner.account_id)

      Fixtures.Catalog.create_action(
        runner: mismatch_runner,
        action_id: id <> ".extra",
        pack_id: id,
        pack_version: "0.1.0",
        pack_hash: hash
      )

      Cache.refresh(state, {:ok, catalog_json(id)})
      assert Repo.reload!(rejected).trust_state == :rejected
      drift = Repo.reload!(trusted)
      assert drift.trust_state == :pending
      assert drift.hash == trusted.hash
      assert drift.pending_hash == hash
      assert Repo.reload!(mismatch).trust_state == :pending
    end

    test "an exact deployment below the retirement floor stays pending", %{state: state} do
      id = "refresh-floor"
      hash = "sha256:" <> String.duplicate("b", 64)
      runner = Fixtures.Runners.create_runner()
      info = %{"version" => "0.1.0", "hash" => hash}

      assert {:ok, _runner} =
               Catalog.observe_state(runner, %{"packs" => %{id => info}, "actions" => []})

      [pending] = Fixtures.Catalog.list_pack_versions(runner.account_id)

      loaded = Cache.refresh(state, {:ok, catalog_json(id, retired_below: "0.2.0")})
      assert loaded.digest != state.digest
      assert Repo.reload!(pending).trust_state == :pending
    end
  end

  describe "refresh/2" do
    setup :seed_registry

    test "a byte-identical body is not swapped in twice", %{state: state} do
      body = catalog_json("nginx")

      loaded = Cache.refresh(state, {:ok, body})
      assert_received :installed

      unchanged = Cache.refresh(loaded, {:ok, body})
      refute_received :installed

      assert unchanged.source == :remote
      assert unchanged.loaded_at == loaded.loaded_at
      assert DateTime.compare(unchanged.checked_at, loaded.checked_at) in [:gt, :eq]
      assert Enum.map(Cache.current(), & &1.id) == ["nginx"]
    end

    test "a body that re-encodes to the same catalog is not swapped in", %{state: state} do
      document = catalog_document("nginx", [])

      loaded = Cache.refresh(state, {:ok, Jason.encode!(document)})
      assert_received :installed

      # Same document, different bytes: the digest moves, the snapshot doesn't.
      unchanged = Cache.refresh(loaded, {:ok, Jason.encode!(document, pretty: true)})

      refute_received :installed
      assert unchanged.digest != loaded.digest
      assert unchanged.loaded_at == loaded.loaded_at
      assert DateTime.compare(unchanged.checked_at, loaded.checked_at) in [:gt, :eq]
    end

    test "a malformed publish holds the last-good catalog", %{state: state} do
      kept = Cache.refresh(state, {:ok, "{garbage"})

      refute_received :installed
      assert kept.digest == state.digest
      assert kept.checked_at == state.checked_at
      assert Enum.map(Cache.current(), & &1.id) == ["redis"]
    end
  end

  describe "boot" do
    test "the running cache is populated from the bundled catalog" do
      # checked_at stays nil until a registry body validates — boot reached no
      # registry, so an alert on its staleness must not fire on a fresh node.
      assert %{
               source: :bundled,
               checked_at: nil,
               loaded_at: %DateTime{},
               count: count
             } = Cache.status()

      assert count > 0
      assert Cache.current() != []
      assert map_size(Cache.trust_snapshot().baseline) > 0
    end

    test "status stays readable while the cache process is busy fetching" do
      # A hung registry keeps the process inside its inline fetch; the
      # staleness gauge's read must not queue behind it.
      expected = Cache.status()
      :ok = :sys.suspend(Cache)

      try do
        task = Task.async(&Cache.status/0)
        assert Task.await(task, 1_000) == expected
      after
        :sys.resume(Cache)
      end
    end
  end
end
