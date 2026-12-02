defmodule EmisarWeb.MCPRPCControllerTest do
  use EmisarWeb.ConnCase, async: false
  import EmisarWeb.MCPContractAssertions
  import ExUnit.CaptureLog
  alias Emisar.{Accounts, ApiKeys, Catalog, Crypto, Repo, Runners}
  alias Emisar.ApiKeys.ApiKey
  alias Emisar.MCPOperations.Operation
  alias EmisarWeb.MCP.SchemaRegistry

  setup do
    account = Fixtures.Accounts.create_account()

    user = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

    subject = Fixtures.Subjects.subject_for(user)
    {:ok, raw, key} = ApiKeys.create_key(%{name: "rpc", kind: :mcp}, subject)

    {:ok, account: account, user: user, subject: subject, raw: raw, key: key}
  end

  describe "authentication and strict ingress" do
    test "missing bearer returns a correlated JSON-RPC challenge", %{conn: conn} do
      response = rpc(conn, "initialize", %{}, "missing-bearer")
      body = json_response(response, 401)

      assert body == %{
               "jsonrpc" => "2.0",
               "id" => "missing-bearer",
               "error" => %{"code" => -32_001, "message" => "unauthorized"}
             }

      assert [challenge] = get_resp_header(response, "www-authenticate")
      assert challenge =~ "resource_metadata="
    end

    test "made-up keys buy no fresh allowance past the per-address cap", %{conn: conn} do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)
      group = System.unique_integer([:positive]) |> rem(0xFFFF) |> Integer.to_string(16)
      address = "2001:db8:#{group}::1"
      client = EmisarWeb.RequestContext.rate_limit_key(address)

      for _ <- 1..1_200 do
        assert Emisar.RateLimiter.check({"mcp_ip", client}, 1_200, 60_000) == :ok
      end

      response =
        conn
        |> put_req_header("x-forwarded-for", "#{address}, 8.233.97.247")
        |> authorize("emk-" <> Base.encode16(:crypto.strong_rand_bytes(24)))
        |> rpc("ping", %{}, "flooded")

      assert json_response(response, 429) == %{
               "jsonrpc" => "2.0",
               "id" => "flooded",
               "error" => %{"code" => -32_000, "message" => "Too many requests. Retry in 60s."}
             }
    end

    test "a key with its own allowance left is refused once its workspace's is spent", %{
      conn: conn,
      account: account,
      raw: raw
    } do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)

      # Other keys spent this runner-less workspace's allowance this minute;
      # this key has made no calls at all.
      :ok = Fixtures.Throttle.cap("mcp_account", account.id, 300, 60_000)

      response = conn |> authorize(raw) |> rpc("ping", %{}, "shared")

      assert json_response(response, 429) == %{
               "jsonrpc" => "2.0",
               "id" => "shared",
               "error" => %{
                 "code" => -32_000,
                 "message" =>
                   "This workspace has used its MCP request allowance for this minute. Retry in 60s."
               }
             }

      assert get_resp_header(response, "retry-after") == ["60"]
    end

    test "invalid and revoked bearers have the same unauthorized shape", %{
      conn: conn,
      raw: raw,
      key: key,
      subject: subject
    } do
      invalid =
        conn
        |> authorize("emk-" <> String.duplicate("x", 48))
        |> rpc("ping")
        |> json_response(401)

      assert invalid["error"]["code"] == -32_001

      assert {:ok, _revoked} = ApiKeys.revoke_api_key(key, subject)

      revoked =
        build_conn()
        |> authorize(raw)
        |> rpc("ping")
        |> json_response(401)

      assert revoked["error"]["code"] == -32_001
    end

    test "the auth scheme is case-insensitive, as RFC 9110 requires", %{conn: conn, raw: raw} do
      response =
        conn
        |> put_req_header("authorization", "bearer " <> raw)
        |> rpc("ping")
        |> json_response(200)

      assert response["error"] == nil
    end

    test "a disabled account's static key is unauthorized without usage side effects", %{
      account: account,
      key: key,
      raw: raw,
      subject: subject
    } do
      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "support incident",
                 subject
               )

      body =
        build_conn()
        |> authorize(raw)
        |> rpc("ping")
        |> json_response(401)

      assert body["error"] == %{"code" => -32_001, "message" => "unauthorized"}
      assert is_nil(Repo.reload(key).last_used_at)
    end

    test "a pending invitee's static key is unauthorized without usage side effects", %{
      user: user,
      key: key,
      raw: raw
    } do
      {_token, digest} = Crypto.user_invite_token()

      user
      |> Ecto.Changeset.change(invitation_token_digest: digest, invitation_accepted_at: nil)
      |> Repo.update!()

      body =
        build_conn()
        |> authorize(raw)
        |> rpc("ping")
        |> json_response(401)

      assert body["error"] == %{"code" => -32_001, "message" => "unauthorized"}
      assert is_nil(Repo.reload(key).last_used_at)
    end

    test "decoded duplicate keys are rejected before authentication", %{conn: conn} do
      raw =
        ~s({"jsonrpc":"2.0","id":"duplicate","method":"tools/call","params":{"name":"run_action","arguments":{"args":{"job_id":1,"job\u005fid":2}}}})

      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", raw)
        |> json_response(400)

      assert body == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_700, "message" => "Parse error"}
             }
    end

    test "the raw request cap fails without trusting a prefixed id", %{conn: conn} do
      raw = String.duplicate(" ", 128 * 1024 + 1)

      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", raw)
        |> json_response(413)

      assert body == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => "Request body too large"}
             }
    end

    test "malformed JSON is an uncorrelated parse error", %{conn: conn, raw: raw} do
      body =
        conn
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", "{not valid json")
        |> json_response(400)

      assert %{"id" => nil, "error" => %{"code" => -32_700}} = body
    end
  end

  describe "JSON-RPC envelope" do
    test "string, negative, and arbitrarily large integer ids round-trip", %{raw: raw} do
      for id <- ["007", -42, 9_007_199_254_740_993_123_456_789] do
        body =
          build_conn()
          |> authorize(raw)
          |> rpc("ping", %{}, id)
          |> json_response(200)

        assert body == %{"jsonrpc" => "2.0", "id" => id, "result" => %{}}
      end
    end

    test "envelope fields in the query string are ignored", %{raw: raw} do
      no_method =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post("/api/mcp/rpc?method=ping", Jason.encode!(%{jsonrpc: "2.0", id: 1}))
        |> json_response(400)

      assert no_method["error"]["code"] == -32_600

      # A body with no params never borrows them from the query string.
      no_params =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(
          "/api/mcp/rpc?params[name]=list_packs&params[arguments][query]=x",
          Jason.encode!(%{jsonrpc: "2.0", id: 2, method: "tools/call"})
        )
        |> json_response(200)

      assert %{"id" => 2, "error" => %{}} = no_params
      refute Map.has_key?(no_params, "result")
    end

    test "invalid JSON-RPC id types fail with id null", %{raw: raw} do
      for id <- [nil, true, 1.5, [], %{"nested" => 1}] do
        payload = %{jsonrpc: "2.0", id: id, method: "ping", params: %{}}

        body =
          build_conn()
          |> authorize(raw)
          |> put_req_header("content-type", "application/json")
          |> post(~p"/api/mcp/rpc", Jason.encode!(payload))
          |> json_response(400)

        assert body == %{
                 "jsonrpc" => "2.0",
                 "id" => nil,
                 "error" => %{"code" => -32_600, "message" => "invalid request"}
               }
      end
    end

    test "an id too large to echo inside the response budget fails uncorrelated", %{raw: raw} do
      payload = %{
        jsonrpc: "2.0",
        id: String.duplicate("i", 4_097),
        method: "ping",
        params: %{}
      }

      response =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", Jason.encode!(payload))

      assert byte_size(response.resp_body) < 512 * 1_024

      assert json_response(response, 400) == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => "invalid request"}
             }
    end

    test "missing method and non-object params fail cleanly", %{conn: conn, raw: raw} do
      missing_method =
        conn
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", Jason.encode!(%{jsonrpc: "2.0", id: 1}))
        |> json_response(400)

      assert missing_method["error"]["code"] == -32_600

      invalid_params =
        build_conn()
        |> authorize(raw)
        |> rpc("initialize", ["not", "an", "object"])
        |> json_response(200)

      assert invalid_params["error"] == %{
               "code" => -32_602,
               "message" => "params must be an object"
             }
    end

    test "unknown methods and malformed tool calls remain correlated", %{conn: conn, raw: raw} do
      unknown =
        conn
        |> authorize(raw)
        |> rpc("does/not/exist", %{}, "unknown")
        |> json_response(200)

      assert %{"id" => "unknown", "error" => %{"code" => -32_601}} = unknown

      malformed =
        build_conn()
        |> authorize(raw)
        |> rpc("tools/call", %{"arguments" => %{}}, "bad-call")
        |> json_response(200)

      assert %{"id" => "bad-call", "error" => %{"code" => -32_602}} = malformed
    end

    test "unknown fixed tools return an in-band structured error", %{conn: conn, raw: raw} do
      body =
        conn
        |> authorize(raw)
        |> rpc("tools/call", %{"name" => "linux.uptime", "arguments" => %{}})
        |> json_response(200)

      assert body["result"]["isError"] == true
      assert get_in(body, ["result", "structuredContent", "error", "code"]) == "unknown_tool"

      assert get_in(body, ["result", "structuredContent", "error", "message"]) ==
               "Unknown tool. Emisar exposes only its #{SchemaRegistry.tool_count()} fixed API tools; " <>
                 "an action id like 'postgres.restart' is not a tool. Discover with find_actions/get_action, then dispatch via run_action."
    end

    test "an unknown tool from a wrong-kind key is refused before the tool count leaks", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, audit_raw, _key} =
        ApiKeys.create_key(%{name: "audit", kind: :audit_export}, subject)

      body =
        conn
        |> authorize(audit_raw)
        |> rpc("tools/call", %{"name" => "linux.uptime", "arguments" => %{}})
        |> json_response(200)

      assert body["error"]["code"] == -32_002
      refute body["result"]
    end

    test "unknown tool telemetry correlates calls without logging their contents", %{raw: raw} do
      :ok = Logger.put_application_level(:emisar_web, :info)
      on_exit(fn -> Logger.delete_application_level(:emisar_web) end)

      tool = "sentinel.unknown_tool"
      secret = "sentinel_DO_NOT_LOG_call_value"

      log =
        capture_log([level: :info], fn ->
          for arguments <- [
                %{"value" => secret, "nested" => %{"n" => 1}},
                %{"nested" => %{"n" => 1}, "value" => secret},
                %{"value" => secret, "nested" => %{"n" => 2}}
              ] do
            body =
              build_conn()
              |> authorize(raw)
              |> rpc("tools/call", %{"name" => tool, "arguments" => arguments})
              |> json_response(200)

            assert get_in(body, ["result", "structuredContent", "error", "code"]) ==
                     "unknown_tool"
          end
        end)

      fingerprints =
        Regex.scan(~r/mcp_call_fingerprint=([0-9a-f]{64})/, log, capture: :all_but_first)
        |> List.flatten()

      assert [first, second, different] = fingerprints
      assert first == second
      refute first == different
      assert length(String.split(log, "mcp.unknown_tool")) == 4
      assert log =~ "mcp_tool=unknown"
      assert log =~ "mcp_unknown_tool_shape=action_id"
      refute log =~ tool
      refute log =~ secret
      refute log =~ raw
    end

    test "every tool returns the exact validation details contract", %{raw: raw} do
      Enum.each(SchemaRegistry.tool_names(), fn tool ->
        body =
          build_conn()
          |> authorize(raw)
          |> rpc("tools/call", %{
            "name" => tool,
            "arguments" => %{"unexpected" => "not accepted"}
          })
          |> json_response(200)

        result = get_in(body, ["result", "structuredContent"])
        assert_valid_tool_result(tool, result)
        assert result["error"]["code"] == "invalid_args", tool
        details = result["error"]["details"]
        assert details["schema_version"] == 1, tool
        assert details["stage"] in ~w(tool_call arguments action_arguments), tool
        assert is_binary(details["kind"]), tool
        assert [_first_issue | _rest] = details["issues"]
      end)
    end

    test "published input schemas reject non-objects and scalar string coercion", %{raw: raw} do
      cases = [
        {"list_packs", false, "$", "type"},
        {"list_runners", %{"limit" => "50"}, "$.limit", "type"},
        {"list_runners", %{"issues_only" => "true"}, "$.issues_only", "type"}
      ]

      for {tool, arguments, path, code} <- cases do
        body =
          build_conn()
          |> authorize(raw)
          |> rpc("tools/call", %{"name" => tool, "arguments" => arguments})
          |> json_response(200)

        result = get_in(body, ["result", "structuredContent"])
        assert_valid_tool_result(tool, result)
        assert result["error"]["code"] == "invalid_args"
        assert result["error"]["details"]["kind"] == "type"

        assert %{"path" => path, "code" => code} in result["error"]["details"]["issues"]
      end
    end

    test "validation details preserve semantic failure kinds and field paths", %{raw: raw} do
      cases = [
        {"list_runners", %{"limit" => "many"}, "type", "$.limit", "type"},
        {"run_action",
         %{
           "action_id" => 7,
           "pack_ref" => "linux@1.0.0/sha256:" <> String.duplicate("a", 64),
           "runner_refs" => ["node~" <> String.duplicate("a", 32)],
           "args" => %{},
           "reason" => "Inspect uptime"
         }, "type", "$.action_id", "type"},
        {"run_action",
         %{
           "action_id" => "linux.uptime",
           "pack_ref" => "linux@1.0.0/sha256:" <> String.duplicate("a", 64),
           "runner_refs" => ["not-a-runner-ref"],
           "args" => %{},
           "reason" => "Inspect uptime"
         }, "format", "$.runner_refs", "format"},
        {"run_action",
         %{
           "action_id" => "linux.uptime",
           "pack_ref" => "linux@1.0.0/sha256:" <> String.duplicate("a", 64),
           "runner_refs" => [7],
           "args" => %{},
           "reason" => "Inspect uptime"
         }, "type", "$.runner_refs", "type"},
        {"get_operation", %{"operation_id" => 7}, "type", "$.operation_id", "type"},
        {"wait_for_run",
         %{
           "run_id" => Ecto.UUID.generate(),
           "runbook_execution_id" => Ecto.UUID.generate()
         }, "conflict", "$.run_id", "conflict"},
        {"list_runbooks", %{"cursor" => 7}, "type", "$.cursor", "type"},
        {"create_runbook_draft",
         %{
           "title" => 7,
           "slug" => nil,
           "description" => nil,
           "definition" => Emisar.Fixtures.Runbooks.default_definition()
         }, "type", "$.title", "type"},
        {"execute_runbook", %{"runbook_ref" => "diagnose@1", "reason" => 7}, "type", "$.reason",
         "type"},
        {"recent_runs", %{"scope" => "global"}, "enum", "$.scope", "enum"}
      ]

      Enum.each(cases, fn {tool, arguments, kind, path, code} ->
        body =
          build_conn()
          |> authorize(raw)
          |> rpc("tools/call", %{"name" => tool, "arguments" => arguments})
          |> json_response(200)

        result = get_in(body, ["result", "structuredContent"])
        assert_valid_tool_result(tool, result)
        assert result["error"]["code"] == "invalid_args", tool
        assert result["error"]["details"]["kind"] == kind, tool

        assert Enum.any?(
                 result["error"]["details"]["issues"],
                 &(&1 == %{"path" => path, "code" => code})
               ),
               tool
      end)
    end

    test "logs one safe event for validation and none for other outcomes", %{
      conn: conn,
      raw: raw,
      key: key,
      account: account,
      subject: subject
    } do
      Fixtures.Accounts.create_subscription(account, "team")
      :ok = Logger.put_application_level(:emisar_web, :info)
      on_exit(fn -> Logger.delete_application_level(:emisar_web) end)

      sentinel = "sentinel_DO_NOT_LOG_7f6c"

      assert {:ok, _key} =
               ApiKeys.record_client_info(key, %{
                 "name" => "Claude Code #{sentinel}",
                 "version" => "2.3.4"
               })

      log =
        capture_log([level: :info], fn ->
          body =
            conn
            |> put_req_header("user-agent", "emisar-mcp/1.2.3 #{sentinel}")
            |> put_req_header("emisar-attestation", sentinel)
            |> put_req_header(
              "emisar-client-metadata",
              Jason.encode!(%{"device" => sentinel})
            )
            |> authorize(raw)
            |> rpc("tools/call", %{
              "name" => "list_packs",
              "arguments" => %{
                sentinel => %{
                  "reason" => sentinel,
                  "runner_refs" => [sentinel]
                }
              }
            })
            |> json_response(200)

          assert get_in(body, ["result", "structuredContent", "error", "code"]) ==
                   "invalid_args"
        end)

      assert length(String.split(log, "mcp.validation_failed")) == 2
      assert log =~ "mcp_tool=list_packs"
      assert log =~ "mcp_validation_stage=arguments"
      assert log =~ "mcp_validation_kind=unknown"
      assert log =~ "mcp_validation_issues=$:unknown"
      assert log =~ "mcp_client_name=claude"
      assert log =~ "mcp_client_version=2.3.4"
      assert log =~ "mcp_bridge_version=1.2.3"
      assert log =~ "mcp_client_lineage="
      assert log =~ ~r/mcp_call_fingerprint=[0-9a-f]{64}/
      refute log =~ sentinel
      refute log =~ raw

      field_log =
        capture_log([level: :info], fn ->
          body =
            build_conn()
            |> authorize(raw)
            |> rpc("tools/call", %{
              "name" => "list_packs",
              "arguments" => %{"limit" => "50"}
            })
            |> json_response(200)

          assert get_in(body, ["result", "structuredContent", "error", "code"]) ==
                   "invalid_args"
        end)

      assert field_log =~ "mcp_validation_issues=$.limit:type"

      clean_log =
        capture_log([level: :info], fn ->
          success =
            build_conn()
            |> authorize(raw)
            |> rpc("ping")
            |> json_response(200)

          assert success["result"] == %{}

          unknown =
            build_conn()
            |> authorize(raw)
            |> rpc("tools/call", %{"name" => sentinel, "arguments" => %{}})
            |> json_response(200)

          assert get_in(unknown, ["result", "structuredContent", "error", "code"]) ==
                   "unknown_tool"

          invalid_operation =
            build_conn()
            |> authorize(raw)
            |> put_req_header("emisar-operation-id", "invalid")
            |> rpc("tools/call", %{
              "name" => "run_action",
              "arguments" => %{
                "action_id" => "linux.uptime",
                "pack_ref" => "linux@1.0.0/sha256:" <> String.duplicate("a", 64),
                "runner_refs" => ["node~" <> String.duplicate("a", 32)],
                "args" => %{},
                "reason" => "Inspect uptime"
              }
            })
            |> json_response(200)

          assert get_in(
                   invalid_operation,
                   ["result", "structuredContent", "error", "code"]
                 ) == "invalid_operation"

          assert get_in(
                   invalid_operation,
                   ["result", "structuredContent", "error", "message"]
                 ) =~ "do not re-edit valid args or retry in a loop"

          {:ok, audit_raw, _audit_key} =
            ApiKeys.create_key(%{name: "audit", kind: :audit_export}, subject)

          denied =
            build_conn()
            |> authorize(audit_raw)
            |> rpc("tools/list")
            |> json_response(200)

          assert denied["error"]["code"] == -32_002
        end)

      refute clean_log =~ "mcp.validation_failed"
      assert clean_log =~ "mcp.unknown_tool"
      assert clean_log =~ "mcp_unknown_tool_shape=other"
      assert clean_log =~ ~r/mcp_call_fingerprint=[0-9a-f]{64}/
      refute clean_log =~ sentinel
      refute clean_log =~ raw
    end

    test "a preflight-rejected dispatch logs one safe event without argument values", %{
      conn: conn,
      raw: raw
    } do
      :ok = Logger.put_application_level(:emisar_web, :info)
      on_exit(fn -> Logger.delete_application_level(:emisar_web) end)

      sentinel = "sentinel_DO_NOT_LOG_9b1d"
      pack_ref = "linux@1.0.0/sha256:" <> String.duplicate("a", 64)

      log =
        capture_log([level: :info], fn ->
          body =
            conn
            |> authorize(raw)
            |> rpc("tools/call", %{
              "name" => "run_action",
              "arguments" => %{
                "action_id" => "linux.uptime",
                "pack_ref" => pack_ref,
                "runner_refs" => ["node~" <> String.duplicate("a", 32)],
                "args" => %{"value" => sentinel},
                "reason" => sentinel,
                "evidence" => sentinel,
                "expected" => sentinel
              }
            })
            |> json_response(200)

          assert get_in(body, ["result", "structuredContent", "error", "code"]) ==
                   "target_contract_changed"
        end)

      assert length(String.split(log, "mcp.dispatch_rejected")) == 2
      assert log =~ "mcp_dispatch_reject_reason=target_contract_changed"
      assert log =~ "mcp_action_id=linux.uptime"
      assert log =~ "mcp_pack_ref=#{pack_ref}"
      assert log =~ "mcp_tool=run_action"
      assert log =~ ~r/mcp_call_fingerprint=[0-9a-f]{64}/
      refute log =~ sentinel
      refute log =~ raw
    end

    test "a host-rejected dispatch logs one safe event without private host or request values", %{
      conn: conn,
      raw: raw,
      account: account,
      subject: subject
    } do
      :ok = Logger.put_application_level(:emisar_web, :info)
      on_exit(fn -> Logger.delete_application_level(:emisar_web) end)

      sentinel = "sentinel_DO_NOT_LOG_host_9b1d"
      runner = Fixtures.Runners.create_runner(account_id: account.id)
      hash = Fixtures.Catalog.default_pack_hash()
      pack_ref = Fixtures.Catalog.default_pack_ref()

      assert {:ok, _} =
               Catalog.observe_state(runner, %{
                 "hostname" => runner.hostname,
                 "version" => runner.runner_version,
                 "labels" => runner.labels,
                 "packs" => %{"fixture-pack" => %{"version" => "1.0", "hash" => hash}},
                 "actions" => [
                   %{
                     "id" => "linux.uptime",
                     "pack_id" => "fixture-pack",
                     "title" => "Uptime",
                     "kind" => "exec",
                     "risk" => "low",
                     "description" => "Reports uptime + load.",
                     "side_effects" => ["reads /proc"],
                     "args" => [],
                     "examples" => [],
                     "primary_executable_available" => false,
                     "missing_executable" => sentinel
                   }
                 ]
               })

      [version] = Fixtures.Catalog.list_pack_versions(account.id)
      assert {:ok, _} = Catalog.trust_pack_version(version.id, subject)
      assert {:ok, ref} = Runners.public_ref(runner)

      log =
        capture_log([level: :info], fn ->
          result =
            conn
            |> authorize(raw)
            |> put_req_header("emisar-operation-id", "op_044NN9NMDZ1T76NARWCKM5A0D6")
            |> rpc("tools/call", %{
              "name" => "run_action",
              "arguments" => %{
                "action_id" => "linux.uptime",
                "pack_ref" => pack_ref,
                "runner_refs" => [ref],
                "args" => %{},
                "reason" => sentinel,
                "evidence" => sentinel,
                "expected" => sentinel
              }
            })
            |> json_response(200)
            |> get_in(["result", "structuredContent"])

          assert_valid_tool_result("run_action", result)
          assert result["error"]["code"] == "action_unavailable"
          assert result["error"]["retryable"] == false
          assert result["dispatch_started"] == false
          refute Jason.encode!(result) =~ sentinel
        end)

      assert length(String.split(log, "mcp.dispatch_rejected")) == 2
      assert log =~ "mcp_dispatch_reject_reason=action_unavailable"
      assert log =~ "mcp_action_id=linux.uptime"
      assert log =~ "mcp_pack_ref=#{pack_ref}"
      assert log =~ ~r/mcp_call_fingerprint=[0-9a-f]{64}/
      refute log =~ sentinel
      refute log =~ raw
    end
  end

  describe "notifications" do
    test "every notification is silent and a mutation notification creates nothing", %{
      raw: raw
    } do
      payloads = [
        %{jsonrpc: "2.0", method: "notifications/initialized", params: %{}},
        %{jsonrpc: "2.0", method: "unknown/notification", params: %{}},
        %{
          jsonrpc: "2.0",
          method: "tools/call",
          params: %{
            name: "create_runbook_draft",
            arguments: %{title: "Must not persist", steps: []}
          }
        }
      ]

      Enum.each(payloads, fn payload ->
        response =
          build_conn()
          |> authorize(raw)
          |> put_req_header("content-type", "application/json")
          |> post(~p"/api/mcp/rpc", Jason.encode!(payload))

        assert response.status == 202
        assert response.resp_body == ""
      end)

      refute Repo.exists?(Operation)
    end

    test "cancellation notifications are also bodyless", %{conn: conn, raw: raw} do
      payload = %{
        jsonrpc: "2.0",
        method: "notifications/cancelled",
        params: %{requestId: "request-1", reason: "client stopped waiting"}
      }

      response =
        conn
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", Jason.encode!(payload))

      assert response.status == 202
      assert response.resp_body == ""
    end
  end

  describe "initialize and protocol lifecycle" do
    test "negotiates supported protocol versions and fixed capabilities", %{raw: raw} do
      for version <- ~w(2025-11-25 2025-06-18) do
        body =
          build_conn()
          |> authorize(raw)
          |> rpc("initialize", %{"protocolVersion" => version})
          |> json_response(200)

        assert body["result"]["protocolVersion"] == version
        assert body["result"]["serverInfo"]["name"] == "emisar"
        assert get_in(body, ["result", "capabilities", "tools", "listChanged"]) == false
      end

      legacy =
        build_conn()
        |> authorize(raw)
        |> rpc("initialize", %{"protocolVersion" => "2024-11-05"})
        |> json_response(200)

      assert legacy["result"]["protocolVersion"] == "2025-11-25"
    end

    test "records only bounded known clientInfo fields", %{conn: conn, raw: raw, key: key} do
      body =
        conn
        |> authorize(raw)
        |> rpc("initialize", %{
          "clientInfo" => %{
            "name" => "Claude Code",
            "title" => "Claude",
            "version" => "1.2.3",
            "junk" => "drop"
          }
        })
        |> json_response(200)

      assert body["result"]["instructions"] =~ "recover through its operation ID"
      assert body["result"]["instructions"] =~ "the exact `approval.url`"

      reloaded = Repo.get!(ApiKey, key.id)

      assert reloaded.last_client_info == %{
               "name" => "Claude Code",
               "title" => "Claude",
               "version" => "1.2.3"
             }
    end

    test "a key in its last week tells the agent to warn the user", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      expires_at = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, raw, key} = ApiKeys.create_key(%{name: "ending", expires_at: expires_at}, subject)
      expires = Calendar.strftime(key.expires_at, "%-d %b %Y at %H:%M UTC")

      body = conn |> authorize(raw) |> rpc("initialize") |> json_response(200)
      instructions = body["result"]["instructions"]

      assert String.starts_with?(instructions, EmisarWeb.MCP.Instructions.text())
      assert instructions =~ "expires on #{expires} and does not renew"
      assert instructions =~ "/app/#{account.slug}/agents"
    end

    test "a service account's key points at its own new-key page; an export token is not warned",
         %{conn: conn, account: account, user: user, subject: subject} do
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      {raw, _key} =
        Fixtures.ApiKeys.create_api_key(
          created_by_membership_id: service_account.id,
          issued_by_membership_id: user.id,
          expires_at: soon
        )

      body = conn |> authorize(raw) |> rpc("initialize") |> json_response(200)

      assert body["result"]["instructions"] =~
               "/app/#{account.slug}/settings/service-accounts/#{service_account.id}/keys/new"

      refute body["result"]["instructions"] =~ "/app/#{account.slug}/agents"

      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, export_raw, _export} =
        ApiKeys.create_key(%{name: "siem", kind: :audit_export, expires_at: soon}, subject)

      export_body =
        build_conn() |> authorize(export_raw) |> rpc("initialize") |> json_response(200)

      assert export_body["result"]["instructions"] == EmisarWeb.MCP.Instructions.text()
    end

    test "a key outside its last week gets the plain instructions", %{conn: conn, raw: raw} do
      body = conn |> authorize(raw) |> rpc("initialize") |> json_response(200)
      assert body["result"]["instructions"] == EmisarWeb.MCP.Instructions.text()
    end

    test "the stateless endpoint never assigns or echoes an MCP session id", %{raw: raw} do
      initialize =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-session-id", "client-invented")
        |> rpc("initialize")

      assert get_resp_header(initialize, "mcp-session-id") == []

      ping =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-session-id", "client-invented")
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> rpc("ping")

      assert get_resp_header(ping, "mcp-session-id") == []
    end

    test "omitted params default to an empty initialize object", %{conn: conn, raw: raw} do
      body =
        conn
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "initialize"}))
        |> json_response(200)

      assert body["result"]["protocolVersion"] == "2025-11-25"
    end
  end

  describe "fixed tools" do
    test "tools/list returns exactly the schema-registry descriptors", %{conn: conn, raw: raw} do
      body = conn |> authorize(raw) |> rpc("tools/list") |> json_response(200)
      assert body["result"]["tools"] == SchemaRegistry.tools()
      assert length(body["result"]["tools"]) == 14
    end

    test "non-MCP keys are refused at the tool boundary", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      Fixtures.Accounts.create_subscription(account, "team")
      {:ok, raw, _key} = ApiKeys.create_key(%{name: "audit", kind: :audit_export}, subject)
      body = conn |> authorize(raw) |> rpc("tools/list") |> json_response(200)

      assert body["error"]["code"] == -32_002
      assert body["error"]["data"]["required"] == "mcp"
    end
  end

  describe "bridge key rotation" do
    test "an ordinary authenticated request can acknowledge a pending successor", %{
      conn: conn,
      subject: subject
    } do
      {:ok, raw, key} = ApiKeys.create_key(%{name: "long-lived bridge", kind: :mcp}, subject)
      key = Fixtures.ApiKeys.make_secret_due(key)
      {_successor_raw, prefix, hash} = Crypto.mint("emk-", 12)

      response =
        conn
        |> authorize(raw)
        |> put_req_header("user-agent", "emisar-mcp/1.0.0 (client=test)")
        |> put_req_header("x-emisar-rotation-prefix", prefix)
        |> put_req_header("x-emisar-rotation-hash", Base.encode16(hash, case: :lower))
        |> rpc("ping")

      assert json_response(response, 200)["result"] == %{}

      assert get_resp_header(response, "x-emisar-rotation-ack") == [
               Base.encode16(hash, case: :lower)
             ]

      rotated = Repo.reload!(key)
      assert Repo.get!(ApiKey, rotated.rotated_to_id).expires_at == key.expires_at
    end
  end

  describe "Streamable HTTP transport" do
    test "an early rotation is observed, requested, and acknowledged by the existing bridge protocol",
         %{
           raw: raw,
           key: key,
           subject: subject
         } do
      {_successor_raw, prefix, hash} = Crypto.mint("emk-", 12)
      encoded_hash = Base.encode16(hash, case: :lower)

      request =
        build_conn()
        |> authorize(raw)
        |> put_req_header("user-agent", "emisar-mcp/1.0.0")
        |> put_req_header("x-emisar-rotation-prefix", prefix)
        |> put_req_header("x-emisar-rotation-hash", encoded_hash)

      early = rpc(request, "ping")
      assert json_response(early, 200)["result"] == %{}
      assert get_resp_header(early, "x-emisar-rotation-ack") == []
      assert Repo.reload!(key).auto_rotation_supported
      assert Repo.reload!(key).expires_at == key.expires_at

      assert {:ok, _requested} = ApiKeys.request_api_key_rotation(key, subject)
      rotated = rpc(request, "ping")
      assert get_resp_header(rotated, "x-emisar-rotation-ack") == [encoded_hash]
      retry = rpc(request, "ping")
      assert get_resp_header(retry, "x-emisar-rotation-ack") == [encoded_hash]

      successor = Repo.get!(ApiKey, Repo.reload!(key).rotated_to_id)
      assert {:ok, _} = ApiKeys.revoke_api_key(successor, subject)
      refused = rpc(request, "ping")
      assert json_response(refused, 200)["result"] == %{}
      assert get_resp_header(refused, "x-emisar-rotation-ack") == []
    end

    test "a bridge without a valid proposal does not advertise automatic rotation support", %{
      raw: raw,
      key: key
    } do
      key = Fixtures.ApiKeys.mark_rotation_supported(key)

      response =
        build_conn()
        |> authorize(raw)
        |> put_req_header("user-agent", "emisar-mcp/1.0.0")
        |> put_req_header("x-emisar-rotation-prefix", "invalid-key!")
        |> put_req_header("x-emisar-rotation-hash", String.duplicate("a", 64))
        |> rpc("ping")

      assert json_response(response, 200)["result"] == %{}
      assert get_resp_header(response, "x-emisar-rotation-ack") == []
      refute Repo.reload!(key).auto_rotation_supported
    end

    test "GET and DELETE never open or terminate a session", %{conn: conn} do
      get_response = get(conn, ~p"/api/mcp/rpc")
      assert json_response(get_response, 405)["error"] =~ "only accepts POST"
      assert get_resp_header(get_response, "allow") == ["POST"]

      delete_response = delete(build_conn(), ~p"/api/mcp/rpc")
      assert json_response(delete_response, 405)
    end

    test "cross-origin, content-type, and accept checks run before auth", %{conn: conn} do
      cross_origin =
        conn
        |> put_req_header("origin", "https://evil.example.com")
        |> rpc("initialize")
        |> json_response(403)

      assert cross_origin["error"]["message"] =~ "Cross-origin"

      wrong_type =
        build_conn()
        |> put_req_header("content-type", "text/plain")
        |> post(~p"/api/mcp/rpc", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "ping"}))
        |> json_response(415)

      assert wrong_type["error"]["message"] =~ "application/json"

      wrong_accept =
        build_conn()
        |> put_req_header("accept", "text/event-stream")
        |> rpc("initialize")
        |> json_response(406)

      assert wrong_accept["error"]["message"] =~ "Accept"
    end

    test "same-origin JSON and the combined MCP accept header pass", %{raw: raw} do
      body =
        build_conn()
        |> authorize(raw)
        |> put_req_header("origin", EmisarWeb.Endpoint.url())
        |> put_req_header("accept", "application/json, text/event-stream")
        |> rpc("initialize")
        |> json_response(200)

      assert body["result"]["serverInfo"]["name"] == "emisar"
    end

    test "post-initialize protocol headers are checked but initialize negotiates in-body", %{
      raw: raw
    } do
      unsupported =
        build_conn()
        |> put_req_header("mcp-protocol-version", "1999-01-01")
        |> rpc("ping")
        |> json_response(400)

      # The modern UnsupportedProtocolVersionError shape: a client on a future
      # revision reads `supported` and retries instead of falling back.
      assert unsupported["error"]["code"] == -32_022
      assert unsupported["error"]["message"] =~ "MCP-Protocol-Version"
      assert unsupported["error"]["data"]["requested"] == "1999-01-01"

      assert unsupported["error"]["data"]["supported"] == [
               "2026-07-28",
               "2025-11-25",
               "2025-06-18"
             ]

      supported =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-protocol-version", "2025-06-18")
        |> rpc("ping")
        |> json_response(200)

      assert supported["result"] == %{}

      initialize =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-protocol-version", "not-a-version")
        |> rpc("initialize")
        |> json_response(200)

      assert initialize["result"]["serverInfo"]["name"] == "emisar"
    end
  end

  describe "2026-07-28 stateless revision" do
    test "server/discover returns versions, capabilities, and modern result fields", %{raw: raw} do
      body =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("server/discover")
        |> json_response(200)

      result = body["result"]
      assert result["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18"]
      assert get_in(result, ["capabilities", "tools", "listChanged"]) == false
      assert result["instructions"] =~ "recover through its operation ID"
      assert result["instructions"] =~ "the exact `approval.url`"
      assert result["resultType"] == "complete"
      assert get_in(result, ["_meta", "io.modelcontextprotocol/serverInfo", "name"]) == "emisar"
      assert result["ttlMs"] == 3_600_000
      assert result["cacheScope"] == "private"
    end

    test "server/discover answers a header-less probe (the bridged-stdio case)", %{raw: raw} do
      # A stdio client relayed through the bridge carries no HTTP headers of
      # its own; the probe must still work so the client can pick a version.
      meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}

      body =
        build_conn()
        |> authorize(raw)
        |> rpc("server/discover", %{"_meta" => meta})
        |> json_response(200)

      assert body["result"]["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18"]
      assert body["result"]["resultType"] == "complete"
    end

    test "server/discover also answers a legacy caller, without modern result fields", %{raw: raw} do
      body =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> rpc("server/discover")
        |> json_response(200)

      assert body["result"]["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18"]
      refute Map.has_key?(body["result"], "resultType")
      refute Map.has_key?(body["result"], "ttlMs")
    end

    test "modern tools/list carries resultType, serverInfo, and cache fields — legacy does not",
         %{raw: raw} do
      modern =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("tools/list")
        |> json_response(200)

      assert modern["result"]["tools"] == Jason.decode!(Jason.encode!(SchemaRegistry.tools()))
      assert modern["result"]["resultType"] == "complete"

      assert get_in(modern, ["result", "_meta", "io.modelcontextprotocol/serverInfo", "name"]) ==
               "emisar"

      assert modern["result"]["ttlMs"] == 3_600_000
      assert modern["result"]["cacheScope"] == "private"

      legacy =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> rpc("tools/list")
        |> json_response(200)

      refute Map.has_key?(legacy["result"], "resultType")
      refute Map.has_key?(legacy["result"], "ttlMs")
      refute Map.has_key?(legacy["result"], "_meta")
    end

    test "modern tools/call requires a matching Mcp-Name, plain or base64-wrapped", %{raw: raw} do
      plain =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("tools/call", %{"name" => "bogus_tool"}, [{"mcp-name", "bogus_tool"}])
        |> json_response(200)

      assert plain["result"]["isError"] == true
      assert plain["result"]["resultType"] == "complete"

      encoded = "=?base64?" <> Base.encode64("bogus_tool") <> "?="

      wrapped =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("tools/call", %{"name" => "bogus_tool"}, [{"mcp-name", encoded}])
        |> json_response(200)

      assert wrapped["result"]["isError"] == true

      missing =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("tools/call", %{"name" => "bogus_tool"})
        |> json_response(400)

      assert missing["error"]["code"] == -32_020
      assert missing["error"]["message"] =~ "Mcp-Name"

      mismatched =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("tools/call", %{"name" => "bogus_tool"}, [{"mcp-name", "other_tool"}])
        |> json_response(400)

      assert mismatched["error"]["code"] == -32_020
    end

    test "modern requests reject duplicated routing headers, even with identical values", %{
      raw: raw
    } do
      meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
      body = %{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{"_meta" => meta}}

      duplicated_method =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", "2026-07-28")
        |> put_req_header("mcp-method", "tools/list")
        |> add_req_header("mcp-method", "tools/list")
        |> post(~p"/api/mcp/rpc", Jason.encode!(body))
        |> json_response(400)

      assert duplicated_method["error"]["code"] == -32_020
      assert duplicated_method["error"]["message"] =~ "duplicate mcp-method"

      duplicated_version =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", "2026-07-28")
        |> add_req_header("mcp-protocol-version", "2026-07-28")
        |> put_req_header("mcp-method", "tools/list")
        |> post(~p"/api/mcp/rpc", Jason.encode!(body))
        |> json_response(400)

      assert duplicated_version["error"]["code"] == -32_022
    end

    test "a duplicated Origin header is rejected before auth", %{conn: conn} do
      duplicated =
        conn
        |> put_req_header("origin", EmisarWeb.Endpoint.url())
        |> add_req_header("origin", EmisarWeb.Endpoint.url())
        |> rpc("initialize")
        |> json_response(403)

      assert duplicated["error"]["message"] =~ "Cross-origin"
    end

    test "modern requests reject a missing or mismatched Mcp-Method header", %{raw: raw} do
      meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
      body = %{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{"_meta" => meta}}

      missing =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", "2026-07-28")
        |> post(~p"/api/mcp/rpc", Jason.encode!(body))
        |> json_response(400)

      assert missing["error"]["code"] == -32_020
      assert missing["error"]["message"] =~ "Mcp-Method"

      mismatched =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("tools/list", %{}, [{"mcp-method", "tools/call"}])
        |> json_response(400)

      assert mismatched["error"]["code"] == -32_020
    end

    test "the protocol version header and _meta declaration must agree", %{raw: raw} do
      meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
      body = %{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{"_meta" => meta}}

      # _meta declares modern but the header carries a legacy version.
      header_behind =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> put_req_header("mcp-method", "tools/list")
        |> post(~p"/api/mcp/rpc", Jason.encode!(body))
        |> json_response(400)

      assert header_behind["error"]["code"] == -32_020

      # The modern header without the matching _meta declaration.
      meta_missing =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-protocol-version", "2026-07-28")
        |> put_req_header("mcp-method", "tools/list")
        |> rpc("tools/list")
        |> json_response(400)

      assert meta_missing["error"]["code"] == -32_020
    end

    test "an unsupported _meta protocol version names the supported set", %{raw: raw} do
      meta = %{"io.modelcontextprotocol/protocolVersion" => "2030-01-01"}
      body = %{jsonrpc: "2.0", id: 7, method: "tools/list", params: %{"_meta" => meta}}

      response =
        build_conn()
        |> authorize(raw)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/mcp/rpc", Jason.encode!(body))
        |> json_response(400)

      assert response["id"] == 7
      assert response["error"]["code"] == -32_022
      assert response["error"]["data"]["requested"] == "2030-01-01"

      assert response["error"]["data"]["supported"] == [
               "2026-07-28",
               "2025-11-25",
               "2025-06-18"
             ]
    end

    test "methods the modern revision removed are 404 method-not-found", %{raw: raw} do
      response =
        build_conn()
        |> authorize(raw)
        |> modern_rpc("ping")

      body = json_response(response, 404)
      assert body["error"]["code"] == -32_601

      # The same ping stays available to legacy clients.
      legacy =
        build_conn()
        |> authorize(raw)
        |> put_req_header("mcp-protocol-version", "2025-06-18")
        |> rpc("ping")
        |> json_response(200)

      assert legacy["result"] == %{}
    end

    test "initialize always selects legacy semantics, even with modern _meta", %{raw: raw} do
      meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}

      body =
        build_conn()
        |> authorize(raw)
        |> rpc("initialize", %{"protocolVersion" => "2026-07-28", "_meta" => meta})
        |> json_response(200)

      assert body["result"]["protocolVersion"] == "2025-11-25"
      refute Map.has_key?(body["result"], "resultType")
    end
  end

  defp authorize(conn, raw), do: put_req_header(conn, "authorization", "Bearer " <> raw)

  # Appends without replacing — put_req_header/3 deduplicates, and the
  # duplicate-singleton tests need the two-copy shape an intermediary can
  # produce.
  defp add_req_header(%Plug.Conn{req_headers: headers} = conn, name, value),
    do: %{conn | req_headers: headers ++ [{name, value}]}

  defp modern_rpc(conn, method, params \\ %{}, extra_headers \\ []) do
    meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
    body = %{jsonrpc: "2.0", id: 1, method: method, params: Map.put(params, "_meta", meta)}

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", method)

    extra_headers
    |> Enum.reduce(conn, fn {name, value}, acc -> put_req_header(acc, name, value) end)
    |> post(~p"/api/mcp/rpc", Jason.encode!(body))
  end

  defp rpc(conn, method, params \\ %{}, id \\ 1) do
    body = %{jsonrpc: "2.0", id: id, method: method, params: params}

    conn
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/mcp/rpc", Jason.encode!(body))
  end
end
