defmodule EmisarWeb.MCPFindActionsRetrievalTest do
  @moduledoc """
  Retrieval benchmark for `find_actions` at production catalog scale.

  Seeds the founder fleet's real pack set (several hundred actions from the
  shipped catalog) across three role-shaped runners, then asserts a golden set of
  operator-language queries each surface their action on PAGE ONE — the page a
  model acts on. Every ranking regression shows up here deterministically,
  without an LLM in the loop.
  """
  use EmisarWeb.ConnCase, async: true
  import EmisarWeb.MCPContractAssertions
  alias Emisar.{ApiKeys, Catalog}

  @catalog :emisar
           |> Application.app_dir("priv/packs/catalog.json")
           |> File.read!()
           |> Jason.decode!()

  # The production trust ledger (2026-07-20), split by realistic host role.
  # Base packs ride on every host, mirroring a real fleet's overlap.
  @base_packs ~w(linux-core systemd-deep debian debugging time-sync showcase)
  @role_packs %{
    "edge-fra-01" =>
      ~w(haproxy traefik envoy network-tls firewall tailscale nic bonding vector cloud-init fs-search),
    "api-iad-02" =>
      ~w(docker nomad consul elixir-beam java-jvm redis typesense zot github-cli git-local grafana victoriametrics victorialogs),
    "pg-primary-iad" =>
      ~w(postgres pglogs pgbouncer patroni pgbackrest cassandra process-forensics iscsi multipath pure-flasharray dell-ipmi frr)
  }

  # {operator query, action ids accepted on page one}. Multiple ids only where
  # the catalog genuinely offers equivalent answers; the FIRST id is the
  # canonical one. Symptom language over tool names wherever an operator would
  # phrase it that way.
  @goldens [
    {"why is postgres slow right now", ~w(postgres.incident_snapshot)},
    {"pg_log_backend_memory_contexts(299392)", ~w(postgres.log_backend_memory_contexts)},
    {"what is this postgres pid doing", ~w(postgres.backend_profile)},
    {"read a backend memory dump", ~w(pglogs.memory_contexts)},
    {"postgres historical wait events", ~w(postgres.wait_history)},
    {"which queries are spilling to disk", ~w(postgres.pg_stat_statements_window)},
    {"why is pg_wal growing", ~w(postgres.wal_pressure)},
    {"pgbouncer clients waiting for a connection", ~w(pgbouncer.pool_pressure)},
    {"did the query plan change", ~w(pglogs.observed_plan postgres.plan_variants)},
    {"which patroni member is the writer", ~w(patroni.cluster_health)},
    {"latest successful pgbackrest backup", ~w(pgbackrest.backup_coverage)},
    {"postgres replication is lagging behind", ~w(postgres.replication_lag)},
    {"what queries are running right now in postgres",
     ~w(postgres.activity_detail postgres.longest_running_queries)},
    {"top slow postgres queries", ~w(postgres.slow_queries postgres.pg_stat_statements_top)},
    {"postgres connections by state", ~w(postgres.activity_states postgres.connections)},
    {"blocked queries waiting on locks", ~w(postgres.lock_blocking_chains postgres.locks)},
    {"is autovacuum keeping up", ~w(postgres.vacuum_status)},
    {"largest tables by size", ~w(postgres.table_sizes postgres.largest_tables_full)},
    {"unused indexes wasting space", ~w(postgres.unused_indexes)},
    {"terminate a stuck postgres backend", ~w(postgres.terminate_backend postgres.cancel_query)},
    {"how close is postgres to transaction id wraparound", ~w(postgres.xid_wraparound_proximity)},
    {"filesystem disk usage on this host", ~w(linux.disk_usage debugging.disk_free)},
    {"running out of inodes", ~w(linux.inode_usage)},
    {"which process owns tcp port 5432", ~w(debugging.lsof_port)},
    {"oom killer events", ~w(debugging.dmesg_oom)},
    {"top processes by cpu", ~w(debugging.processes_top)},
    {"top processes by memory", ~w(debugging.mem_top)},
    {"system uptime and load average", ~w(linux.uptime debugging.loadavg)},
    {"recent failed login attempts", ~w(linux.failed_logins)},
    {"recent kernel messages", ~w(debugging.dmesg_tail)},
    {"software raid array status", ~w(linux.mdadm_status)},
    {"smart health of a disk", ~w(linux.disk_smart)},
    {"restart a systemd service", ~w(linux.systemctl_restart)},
    {"which systemd units failed", ~w(systemd.failed_units)},
    {"why is boot slow", ~w(systemd.analyze_blame systemd.analyze_critical_chain)},
    {"how much disk is the journal using", ~w(systemd.journal_disk_usage)},
    {"list running docker containers", ~w(docker.ps)},
    {"docker disk usage", ~w(docker.system_df)},
    {"logs of a docker container", ~w(docker.logs docker.compose_logs)},
    {"restart a docker container", ~w(docker.restart docker.compose_restart)},
    {"status of a nomad job", ~w(nomad.job_status_one nomad.job_status_all)},
    {"restart a nomad allocation", ~w(nomad.alloc_restart)},
    {"tail logs of a nomad task", ~w(nomad.alloc_logs nomad.alloc_logs_stderr)},
    {"drain a nomad node for maintenance", ~w(nomad.node_drain)},
    {"nomad raft peers", ~w(nomad.operator_raft_list_peers)},
    {"consul cluster members", ~w(consul.members)},
    {"services registered in consul", ~w(consul.list_services consul.agent_services)},
    {"which consul health checks are failing", ~w(consul.list_checks_critical)},
    {"read a consul kv key", ~w(consul.kv_get)},
    {"cassandra ring status", ~w(cassandra.nodetool_status cassandra.nodetool_ring)},
    {"cassandra compaction backlog", ~w(cassandra.nodetool_compactionstats)},
    {"run a cassandra repair", ~w(cassandra.nodetool_repair)},
    {"redis memory used by a key", ~w(redis.memory_usage)},
    {"redis slow log", ~w(redis.slowlog)},
    {"is this redis a master or replica", ~w(redis.role redis.info)},
    {"sentinel address of the current master",
     ~w(redis.sentinel_get_master_addr redis.sentinel_master)},
    {"when does the tls certificate expire", ~w(net.tls_cert_expiry traefik.acme_cert_expiry)},
    {"dns lookup for a record", ~w(net.dig_record)},
    {"trace the network path with packet loss", ~w(net.traceroute_mtr)},
    {"haproxy backend server status",
     ~w(haproxy.show_servers_state haproxy.show_backend haproxy.show_stat)},
    {"take a haproxy server out of rotation", ~w(haproxy.disable_server)},
    {"bgp session state", ~w(frr.bgp_summary frr.bgp_neighbors)},
    {"current iptables rules", ~w(fw.iptables_filter fw.nft_list_ruleset)},
    {"block an ip address", ~w(fw.iptables_block_ip)},
    {"is tailscale connected", ~w(tailscale.status tailscale.netcheck)},
    {"is the clock in sync with ntp", ~w(time.chrony_tracking time.timedatectl time.ntpq_peers)},
    {"find files larger than a gigabyte", ~w(fs.find_large_files)},
    {"world writable files", ~w(fs.find_world_writable)},
    {"git status of a checkout", ~w(git.status)},
    {"list open pull requests", ~w(gh.pr_list)},
    {"rerun a failed github workflow", ~w(gh.workflow_rerun)},
    {"which grafana alerts are firing", ~w(grafana.alerting_state grafana.alerting_rules)},
    {"thread dump of a java process", ~w(jvm.jstack jvm.jstack_blocked)},
    {"jvm heap summary", ~w(jvm.heap_summary)},
    {"top beam processes of an elixir release", ~w(beam.release_top_processes)},
    {"strace a pid for a few seconds", ~w(forensics.strace_pid_short forensics.strace_summary)},
    {"server power state via the bmc", ~w(ipmi.power_status ipmi.chassis_status)},
    {"hardware sensor readings", ~w(ipmi.sensor ipmi.sdr)},
    {"flash array capacity", ~w(pure.arrays_space pure.volumes_space)},
    {"multipath topology", ~w(multipath.topology)},
    {"active iscsi sessions", ~w(iscsi.sessions)},
    {"query logs in victorialogs", ~w(vl.query)},
    {"run an instant promql query", ~w(vm.query_instant)},
    {"tags of an image in the registry", ~w(zot.tags)},
    {"recent 5xx responses from traefik", ~w(traefik.log_grep_5xx)},
    {"pending security updates", ~w(debian.apt_security_check)},
    {"reboot the host", ~w(linux.reboot_host)},
    {"cloud-init status", ~w(cloud-init.status)},
    # "redacted" must reach an action whose text says "redaction" — the pair
    # shares a stem but neither is a prefix of the other, and this query missed
    # its action entirely in a real client certification run.
    {"demonstration result with a parsed json object whose session token comes back redacted",
     ~w(showcase.json_output)}
  ]

  # Symptom-language goldens — vocabulary an operator types under pressure,
  # deliberately using none of the catalog's own words. These are the queries
  # the search_terms enrichment exists for; keep them harder than @goldens.
  @hard_goldens [
    {"the db is slow",
     ~w(postgres.slow_queries postgres.pg_stat_statements_top postgres.longest_running_queries)},
    {"database out of space", ~w(postgres.db_sizes postgres.table_sizes linux.disk_usage)},
    {"the site is down", ~w(traefik.http_host_readiness net.http_probe haproxy.show_stat)},
    {"too many open connections to the database",
     ~w(postgres.connections postgres.activity_states)},
    {"something is eating all the memory", ~w(debugging.mem_top linux.memory)},
    {"something is eating the cpu", ~w(debugging.processes_top)},
    {"server feels sluggish", ~w(debugging.loadavg linux.uptime debugging.processes_top)},
    {"who is hammering the network",
     ~w(debugging.tcp_summary debugging.netstat_connections fw.conntrack_list)},
    {"we might be under attack",
     ~w(linux.failed_logins fw.conntrack_count debugging.netstat_connections)},
    {"disk filling up fast", ~w(linux.disk_usage fs.du_top fs.find_large_files)},
    {"where did all the space go", ~w(fs.du_top fs.find_large_files linux.disk_usage)},
    {"app keeps crashing", ~w(systemd.failed_units linux.journalctl debugging.dmesg_oom)},
    {"service won't start", ~w(linux.systemctl_status systemd.failed_units linux.journalctl)},
    {"is the cache healthy", ~w(redis.info redis.memory_doctor)},
    {"queue is backed up", ~w(redis.xinfo_stream redis.xlen)},
    {"deploy is stuck", ~w(nomad.deployment_status nomad.deployment_list)},
    {"pods keep restarting", ~w(nomad.alloc_status nomad.job_status_one docker.ps)},
    {"certificate about to expire", ~w(net.tls_cert_expiry traefik.acme_cert_expiry)},
    {"clock drift on the host", ~w(time.chrony_tracking time.timedatectl)},
    {"dns not resolving", ~w(net.dig_record tailscale.dns_status)},
    {"packet loss to the datacenter",
     ~w(net.traceroute_mtr debugging.ping_host net.ping_extended)},
    {"load balancer sending traffic to a dead backend",
     ~w(haproxy.show_servers_state traefik.http_services_summary consul.list_checks_critical)},
    {"vpn is flaky", ~w(tailscale.status tailscale.netcheck tailscale.ping)},
    {"storage array degraded", ~w(pure.alerts pure.drives pure.hardware)},
    {"raid rebuild progress", ~w(linux.mdadm_status)},
    {"fans spinning loud", ~w(ipmi.sensor ipmi.sdr_type)},
    {"box needs a restart", ~w(linux.reboot_host)},
    {"what changed on this host recently", ~w(debian.dpkg_changes fs.find_recent_modified)},
    {"jvm is thrashing", ~w(jvm.jstat_gc jvm.heap_summary)},
    {"metrics are missing", ~w(vm.tsdb_status vector.health grafana.datasource_health)},
    {"logs stopped flowing", ~w(vector.health vector.tap vl.streams)},
    {"replica out of sync", ~w(postgres.replication_lag redis.role cassandra.nodetool_netstats)}
  ]

  setup %{conn: conn} do
    account = Fixtures.Accounts.create_account()

    user = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

    subject = Fixtures.Subjects.subject_for(user)

    _policy =
      Fixtures.Policies.create_policy(account_id: account.id, updated_by_membership_id: user.id)

    {:ok, raw, _key} = ApiKeys.create_key(%{name: "retrieval", kind: :mcp}, subject)

    packs_by_id = Map.new(@catalog["packs"], &{&1["id"], &1})

    for {name, role_packs} <- @role_packs do
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: name)
      pack_ids = Enum.filter(@base_packs ++ role_packs, &Map.has_key?(packs_by_id, &1))

      packs =
        Map.new(pack_ids, fn pack_id ->
          pack = packs_by_id[pack_id]
          {pack_id, %{"version" => pack["version"], "hash" => pack["content_hash"]}}
        end)

      actions =
        Enum.flat_map(pack_ids, fn pack_id ->
          Enum.map(packs_by_id[pack_id]["actions"], &Map.put(&1, "pack_id", pack_id))
        end)

      assert {:ok, _runner} =
               Catalog.observe_state(runner, %{
                 "hostname" => runner.hostname,
                 "version" => runner.runner_version,
                 "labels" => runner.labels,
                 "packs" => packs,
                 "actions" => actions
               })
    end

    trust_pending!(subject)

    conn = put_req_header(conn, "authorization", "Bearer " <> raw)
    {:ok, conn: conn}
  end

  # Each query exercises the complete catalog over MCP. Keep the growing set
  # within the normal per-test budget without reducing the inventory or recall.
  for {queries, batch} <- @goldens |> Enum.chunk_every(20) |> Enum.with_index(1) do
    test "every golden operator query surfaces its action on page one (batch #{batch})", %{
      conn: conn
    } do
      inventory =
        Enum.flat_map(@catalog["packs"], fn pack -> Enum.map(pack["actions"], & &1["id"]) end)

      misses =
        Enum.flat_map(unquote(Macro.escape(queries)), fn {query, accepted} ->
          unknown = Enum.reject(accepted, &(&1 in inventory))

          assert unknown == [],
                 "golden expects actions absent from the catalog: #{inspect(unknown)}"

          found =
            conn
            |> find_actions(query)
            |> Enum.map(& &1["action_id"])

          if Enum.any?(accepted, &(&1 in found)) do
            []
          else
            [{query, accepted, Enum.take(found, 5)}]
          end
        end)

      assert misses == [],
             Enum.map_join(misses, "\n", fn {query, accepted, found} ->
               "#{inspect(query)} wanted #{inspect(accepted)}, page one led with #{inspect(found)}"
             end)
    end
  end

  test "hard symptom-language queries surface their action on page one", %{conn: conn} do
    misses =
      Enum.flat_map(@hard_goldens, fn {query, accepted} ->
        found =
          conn
          |> find_actions(query)
          |> Enum.map(& &1["action_id"])

        if Enum.any?(accepted, &(&1 in found)) do
          []
        else
          [{query, accepted, Enum.take(found, 5)}]
        end
      end)

    assert misses == [],
           Enum.map_join(misses, "\n", fn {query, accepted, found} ->
             "#{inspect(query)} wanted #{inspect(accepted)}, page one led with #{inspect(found)}"
           end)
  end

  # A client often sends the WHOLE task as one query. Under pure score order
  # the actions matching the most tokens crowded out the best answer for each
  # individual concept — this verbatim certification query returned neither
  # disk action in its first five, and the client failed recall through no
  # fault of its own. Each concept's group must make the five results a model
  # actually reads.
  test "a blended multi-concept query covers every concept in its first five", %{conn: conn} do
    query =
      "Measure current uptime and load averages, filesystem disk usage, and demonstrate " <>
        "parsed JSON output with a session-token field redacted, across every currently " <>
        "connected runner"

    top_five = conn |> find_actions(query) |> Enum.take(5) |> Enum.map(& &1["action_id"])

    for group <- [
          ~w(linux.uptime debugging.loadavg),
          ~w(linux.disk_usage debugging.disk_free),
          ~w(showcase.json_output)
        ] do
      assert Enum.any?(group, &(&1 in top_five)),
             "expected one of #{inspect(group)} in the first five, got #{inspect(top_five)}"
    end
  end

  # Concept promotion reorders the head out of score order, and a keyset cursor
  # can only advance through a list monotone in its key. Paging a promoting
  # query on a score-derived key resumed at the promoted row rather than after
  # the last emitted one: rows repeated, and when that row was the head the next
  # page WAS the previous page, which never terminates for a client the MCP
  # instructions tell to follow `next` verbatim. Walk the whole chain that way.
  test "paging a promoting query yields each candidate exactly once", %{conn: conn} do
    query =
      "Measure current uptime and load averages, filesystem disk usage, and demonstrate " <>
        "parsed JSON output with a session-token field redacted, across every currently " <>
        "connected runner"

    paged = drain_find_actions(conn, %{"query" => query, "limit" => 5}, 200)

    assert paged == Enum.uniq(paged),
           "a continuation repeated candidates: #{inspect(paged -- Enum.uniq(paged))}"

    # Nothing is skipped either, and the ranking survives paging: a full first
    # page must be the prefix of the drained sequence, in order.
    reference =
      conn
      |> rpc_find_actions(%{"query" => query, "limit" => 15})
      |> Map.fetch!("candidates")
      |> Enum.map(&{&1["action_id"], &1["pack_ref"]})

    assert Enum.take(paged, length(reference)) == reference
  end

  test "an exact action id outranks every lexical distractor", %{conn: conn} do
    for action_id <- ~w(postgres.replication_lag nomad.alloc_logs redis.info linux.disk_usage) do
      assert [%{"action_id" => ^action_id} | _rest] =
               conn |> rpc_find_actions(%{"action_id" => action_id}) |> Map.fetch!("candidates")
    end
  end

  # Budgeted so a re-broken cursor fails the suite instead of hanging it.
  defp drain_find_actions(conn, arguments, budget) do
    if budget == 0, do: flunk("find_actions kept handing back a continuation")

    result = rpc_find_actions(conn, arguments)
    page = Enum.map(result["candidates"], &{&1["action_id"], &1["pack_ref"]})

    case result["next"] do
      %{"tool" => "find_actions", "arguments" => next_arguments} ->
        page ++ drain_find_actions(conn, next_arguments, budget - 1)

      _absent ->
        page
    end
  end

  defp find_actions(conn, query) do
    conn |> rpc_find_actions(%{"query" => query}) |> Map.fetch!("candidates")
  end

  defp rpc_find_actions(conn, arguments) do
    body = %{
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: %{"name" => "find_actions", "arguments" => arguments}
    }

    result =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/mcp/rpc", Jason.encode!(body))
      |> json_response(200)
      |> get_in(["result", "structuredContent"])

    assert_valid_tool_result("find_actions", result)
    assert result["ok"], "find_actions failed: #{inspect(result["error"])}"
    result
  end

  defp trust_pending!(subject) do
    versions = Fixtures.Catalog.list_pack_versions(subject.account.id)

    Enum.each(versions, fn version ->
      if version.trust_state != :trusted do
        assert {:ok, _trusted} = Catalog.trust_pack_version(version.id, subject)
      end
    end)
  end
end
