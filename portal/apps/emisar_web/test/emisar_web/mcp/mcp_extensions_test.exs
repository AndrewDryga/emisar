defmodule EmisarWeb.MCPExtensionsTest do
  use EmisarWeb.ConnCase, async: true
  import EmisarWeb.MCPContractAssertions
  alias Emisar.{ApiKeys, Approvals, Catalog, Crypto, Repo, Runs}
  alias Emisar.MCPOperations.Operation

  @hash "sha256:" <> String.duplicate("b", 64)
  @pack_ref "operations@1.0.0/#{@hash}"
  @operation_id "op_644NN9NMDZ1T76NARWCKM5A0D6"
  @tasks "io.modelcontextprotocol/tasks"
  @skills "io.modelcontextprotocol/skills"
  @skill_uri "skill://respond-to-production-incidents/SKILL.md"
  @skill_path Path.expand(
                "../../../../../../skills/respond-to-production-incidents/SKILL.md",
                __DIR__
              )

  setup %{conn: conn} do
    account = Fixtures.Accounts.create_account()
    user = Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
    subject = Fixtures.Subjects.subject_for(user)

    _policy =
      Fixtures.Policies.create_policy(
        account_id: account.id,
        updated_by_membership_id: user.id,
        rules: %{
          "schema_version" => 2,
          "defaults" => %{
            "low" => "allow",
            "medium" => "allow",
            "high" => "require_approval",
            "critical" => "deny"
          },
          "overrides" => []
        }
      )

    {:ok, raw, key} = ApiKeys.create_key(%{name: "extensions", kind: :mcp}, subject)

    {:ok, conn: authorize(conn, raw), account: account, subject: subject, key: key, raw: raw}
  end

  describe "server/discover" do
    test "a modern discover advertises the extensions; legacy handshakes do not", %{conn: conn} do
      modern = conn |> modern_rpc("server/discover") |> json_response(200)
      capabilities = modern["result"]["capabilities"]

      assert capabilities["resources"] == %{}
      assert capabilities["extensions"] == %{@tasks => %{}, @skills => %{}}

      legacy_discover =
        build_conn()
        |> put_req_header("authorization", get_req_header(conn, "authorization") |> hd())
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> rpc("server/discover")
        |> json_response(200)

      assert legacy_discover["result"]["capabilities"] == %{"tools" => %{"listChanged" => false}}

      initialize =
        build_conn()
        |> put_req_header("authorization", get_req_header(conn, "authorization") |> hd())
        |> rpc("initialize", %{"protocolVersion" => "2025-11-25"})
        |> json_response(200)

      assert initialize["result"]["capabilities"] == %{"tools" => %{"listChanged" => false}}
    end
  end

  describe "tasks extension" do
    test "a client that does not declare tasks keeps the plain run_action result", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      runner = setup_runner!(account, subject, "plain")

      body = conn |> run_action(runner, capabilities: %{}) |> json_response(200)

      assert body["result"]["resultType"] == "complete"
      result = body["result"]["structuredContent"]
      assert_valid_tool_result("run_action", result)
      assert result["operation_id"] == @operation_id
      assert [%{"status" => status}] = result["runs"]
      refute Runs.terminal_status?(String.to_existing_atom(status))

      legacy =
        build_conn()
        |> put_req_header("authorization", get_req_header(conn, "authorization") |> hd())
        |> rpc("tasks/get", %{"taskId" => @operation_id})
        |> json_response(200)

      assert legacy["error"]["code"] == -32_601
    end

    test "an unfinished run becomes a task that completes with the run_action result", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      runner = setup_runner!(account, subject, "task-runner")

      task = conn |> run_action(runner) |> json_response(200) |> Map.fetch!("result")

      assert task["resultType"] == "task"
      assert task["taskId"] == @operation_id
      assert task["status"] == "working"
      assert task["statusMessage"] == "The action was dispatched and has not finished yet."
      assert task["ttlMs"] == 86_400_000
      assert task["pollIntervalMs"] == 5_000
      assert {:ok, _, _} = DateTime.from_iso8601(task["createdAt"])
      refute Map.has_key?(task, "result")

      working = conn |> task_rpc("tasks/get") |> json_response(200) |> Map.fetch!("result")
      assert working["resultType"] == "complete"
      assert working["status"] == "working"
      assert working["statusMessage"] == "The action was dispatched and has not finished yet."

      [run] = Repo.all(Runs.ActionRun)
      assert {:ok, _finished} = Fixtures.Runs.finish(run, %{"status" => "success"})

      completed = conn |> task_rpc("tasks/get") |> json_response(200) |> Map.fetch!("result")
      assert completed["status"] == "completed"
      assert completed["result"]["isError"] == false
      payload = completed["result"]["structuredContent"]
      assert_valid_tool_result("run_action", payload)
      assert payload["operation_id"] == @operation_id
      assert [%{"run_id" => run_id, "status" => "success"}] = payload["runs"]
      assert run_id == run.id
    end

    test "an approval is offered once as a console link, then the task keeps working", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      runner = setup_runner!(account, subject, "approval-runner", risk: "high")

      task =
        conn
        |> run_action(runner, capabilities: elicitation_capabilities())
        |> json_response(200)
        |> Map.fetch!("result")

      [run] = Repo.all(Runs.ActionRun)
      assert run.status == :pending_approval
      request = Repo.one!(Approvals.Request)
      key = "approval-" <> request.id
      url = "#{EmisarWeb.Endpoint.url()}/app/#{account.slug}/approvals/#{request.id}"
      expires = Calendar.strftime(request.expires_at, "%Y-%m-%d %H:%M UTC")

      waiting =
        "Waiting for an authorized person to approve it in Emisar: #{url} (expires #{expires})."

      # The model reads the status message from the very first response: the
      # input request below goes to the user through the client instead.
      assert task["resultType"] == "task"
      assert task["status"] == "input_required"
      assert task["statusMessage"] == waiting
      refute Map.has_key?(task, "inputRequests")

      # Without URL-mode elicitation the link rides the status message alone.
      plain = conn |> task_rpc("tasks/get") |> json_response(200) |> Map.fetch!("result")
      assert plain["status"] == "working"
      assert plain["statusMessage"] == waiting

      asking =
        conn
        |> task_rpc("tasks/get", %{}, elicitation: true)
        |> json_response(200)
        |> Map.fetch!("result")

      assert asking["status"] == "input_required"
      assert asking["statusMessage"] == waiting

      assert asking["inputRequests"] == %{
               key => %{
                 "method" => "elicitation/create",
                 "params" => %{
                   "mode" => "url",
                   "url" => url,
                   "message" =>
                     "This action waits for an authorized person to approve it in Emisar. " <>
                       "Open the approval page to review it, or share the link with an approver. " <>
                       "The decision is made in Emisar, not in this conversation."
                 }
               }
             }

      # A response to a key that is not outstanding is ignored.
      ack =
        conn
        |> task_rpc("tasks/update", %{
          "inputResponses" => %{
            key => %{"action" => "accept"},
            "approval-0190b2a0-0000-7000-8000-000000000009" => %{"action" => "accept"}
          }
        })
        |> json_response(200)

      assert ack["result"]["resultType"] == "complete"
      assert Repo.one!(Operation).answered_input_keys == [key]

      answered =
        conn
        |> task_rpc("tasks/get", %{}, elicitation: true)
        |> json_response(200)
        |> Map.fetch!("result")

      assert answered["status"] == "working"
      assert answered["statusMessage"] == waiting
      refute Map.has_key?(answered, "inputRequests")

      # Answering the link approves nothing: the run still waits for a person.
      assert Repo.reload!(run).status == :pending_approval
    end

    test "a mixed task offers only actionable approvals and keeps polling after expiry", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      first = setup_runner!(account, subject, "first", risk: "high")
      second = setup_runner!(account, subject, "second", risk: "high")
      runners = [first, second]

      created =
        conn
        |> run_action(runners, capabilities: elicitation_capabilities())
        |> json_response(200)

      assert created["result"]["status"] == "input_required"

      by_runner = Repo.all(Runs.ActionRun) |> Map.new(&{&1.runner_id, &1})
      requests = Repo.all(Approvals.Request) |> Map.new(&{&1.run_id, &1})
      old = requests[by_runner[first.id].id]
      live = requests[by_runner[second.id].id]
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      old |> Ecto.Changeset.change(expires_at: past) |> Repo.update!()

      mixed = conn |> task_rpc("tasks/get", %{}, elicitation: true) |> json_response(200)
      assert mixed["result"]["status"] == "input_required"
      assert Map.keys(mixed["result"]["inputRequests"]) == ["approval-" <> live.id]
      assert mixed["result"]["statusMessage"] =~ live.id
      refute mixed["result"]["statusMessage"] =~ old.id

      inline = conn |> run_action(runners, capabilities: %{}) |> json_response(200)
      summaries = Map.new(inline["result"]["structuredContent"]["runs"], &{&1["run_id"], &1})
      expired = summaries[old.run_id]
      assert expired["status"] == "pending_approval"
      assert expired["review"]["status"] == "expired"
      refute Map.has_key?(expired, "approval")
      refute Map.has_key?(expired, "wait_until")
      assert expired["next"]["tool"] == "wait_for_run"
      assert summaries[live.run_id]["approval"]["request_id"] == live.id

      responses = Map.new([old, live], &{"approval-" <> &1.id, %{"action" => "accept"}})
      conn |> task_rpc("tasks/update", %{"inputResponses" => responses}) |> json_response(200)
      assert Repo.one!(Operation).answered_input_keys == ["approval-" <> live.id]

      live |> Ecto.Changeset.change(expires_at: past) |> Repo.update!()
      waiting = conn |> task_rpc("tasks/get", %{}, elicitation: true) |> json_response(200)
      assert waiting["result"]["status"] == "working"
      assert waiting["result"]["statusMessage"] =~ "approval deadline passed"
      refute Map.has_key?(waiting["result"], "inputRequests")
      assert Enum.all?(Repo.all(Runs.ActionRun), &(&1.status == :pending_approval))
    end

    test "tasks/cancel cancels a run that has not reached a runner", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      runner = setup_runner!(account, subject, "cancel-runner", risk: "high")
      conn |> run_action(runner) |> json_response(200)

      ack = conn |> task_rpc("tasks/cancel") |> json_response(200)
      assert ack["result"]["resultType"] == "complete"

      [run] = Repo.all(Runs.ActionRun)
      assert run.status == :cancelled
      assert run.reason_text == "cancelled by the MCP client"

      cancelled = conn |> task_rpc("tasks/get") |> json_response(200) |> Map.fetch!("result")
      assert cancelled["status"] == "cancelled"
      refute Map.has_key?(cancelled, "result")
    end

    test "another key, another account, or an unknown id reads as an unknown task", %{
      conn: conn,
      account: account,
      subject: subject
    } do
      runner = setup_runner!(account, subject, "isolated-runner", risk: "high")
      conn |> run_action(runner) |> json_response(200)

      {:ok, peer_raw, _peer} = ApiKeys.create_key(%{name: "peer", kind: :mcp}, subject)

      other_owner =
        Fixtures.Memberships.create_membership(
          account_id: Fixtures.Accounts.create_account().id,
          role: "owner"
        )
        |> Fixtures.Subjects.subject_for()

      {:ok, foreign_raw, _foreign} =
        ApiKeys.create_key(%{name: "foreign", kind: :mcp}, other_owner)

      for raw <- [peer_raw, foreign_raw], method <- ~w(tasks/get tasks/update tasks/cancel) do
        body = build_conn() |> authorize(raw) |> task_rpc(method) |> json_response(200)

        assert body["error"] == %{
                 "code" => -32_602,
                 "message" => "Failed to retrieve task: Task not found"
               }
      end

      unknown =
        conn
        |> task_rpc("tasks/get", %{"taskId" => "op_000NN9NMDZ1T76NARWCKM5A0D6"})
        |> json_response(200)

      assert unknown["error"]["code"] == -32_602
      assert [%{status: status}] = Repo.all(Runs.ActionRun)
      refute status == :cancelled
    end

    test "task methods require the declared capability and a matching Mcp-Name", %{conn: conn} do
      undeclared =
        conn
        |> modern_rpc("tasks/get", %{"taskId" => @operation_id}, capabilities: %{})
        |> json_response(400)

      assert undeclared["error"]["code"] == -32_021

      assert undeclared["error"]["data"] == %{
               "requiredCapabilities" => %{"extensions" => %{@tasks => %{}}}
             }

      mismatched =
        conn
        |> task_rpc("tasks/get", %{}, headers: [{"mcp-name", "op_000NN9NMDZ1T76NARWCKM5A0D6"}])
        |> json_response(400)

      assert mismatched["error"]["code"] == -32_020

      # A bridge that predates the routing header omits it entirely.
      absent = conn |> task_rpc("tasks/get", %{}, headers: []) |> json_response(200)
      assert absent["error"]["code"] == -32_602
    end
  end

  describe "skills extension" do
    test "lists, describes, and serves the incident skill byte for byte", %{conn: conn} do
      body = File.read!(@skill_path)
      digest = "sha256:" <> Crypto.hash_hex(body)

      listed = conn |> modern_rpc("skills/list") |> json_response(200) |> Map.fetch!("result")
      assert listed["resultType"] == "complete"
      assert listed["cacheScope"] == "private"
      assert [skill] = listed["skills"]
      assert skill["uri"] == @skill_uri
      assert skill["frontmatter"]["name"] == "respond-to-production-incidents"
      assert skill["frontmatter"]["description"] =~ "production incidents"

      assert skill["resources"] == [
               %{"uri" => @skill_uri, "digest" => digest, "size" => byte_size(body)}
             ]

      fetched =
        conn
        |> modern_rpc("skills/get", %{"uri" => @skill_uri})
        |> json_response(200)
        |> Map.fetch!("result")

      assert fetched["skill"] == skill

      read =
        conn
        |> modern_rpc("resources/read", %{"uri" => @skill_uri},
          headers: [{"mcp-name", @skill_uri}]
        )
        |> json_response(200)
        |> Map.fetch!("result")

      assert read["contents"] == [
               %{"uri" => @skill_uri, "mimeType" => "text/markdown", "text" => body}
             ]

      resources = conn |> modern_rpc("resources/list") |> json_response(200)
      assert [%{"uri" => @skill_uri}] = resources["result"]["resources"]

      templates = conn |> modern_rpc("resources/templates/list") |> json_response(200)
      assert templates["result"]["resourceTemplates"] == []
    end

    test "unknown URIs, a mismatched Mcp-Name, and legacy callers are refused", %{conn: conn} do
      for method <- ~w(skills/get resources/read) do
        unknown =
          conn
          |> modern_rpc(method, %{"uri" => "skill://other/SKILL.md"},
            headers: [{"mcp-name", "skill://other/SKILL.md"}]
          )
          |> json_response(200)

        assert unknown["error"]["code"] == -32_602
      end

      mismatched =
        conn
        |> modern_rpc("resources/read", %{"uri" => @skill_uri},
          headers: [{"mcp-name", "skill://x"}]
        )
        |> json_response(400)

      assert mismatched["error"]["code"] == -32_020

      legacy =
        build_conn()
        |> put_req_header("authorization", get_req_header(conn, "authorization") |> hd())
        |> rpc("skills/list")
        |> json_response(200)

      assert legacy["error"]["code"] == -32_601
    end
  end

  defp run_action(conn, runner, opts \\ []) do
    arguments = %{
      "action_id" => "operations.health",
      "pack_ref" => @pack_ref,
      "runner_refs" => Enum.map(List.wrap(runner), &runner_ref/1),
      "args" => %{},
      "reason" => "Check the service before the incident review",
      "wait" => "0"
    }

    conn
    |> put_req_header("emisar-operation-id", @operation_id)
    |> modern_rpc(
      "tools/call",
      %{"name" => "run_action", "arguments" => arguments},
      Keyword.merge([headers: [{"mcp-name", "run_action"}]], opts)
    )
  end

  defp elicitation_capabilities,
    do: %{"extensions" => %{@tasks => %{}}, "elicitation" => %{"url" => %{}}}

  defp task_rpc(conn, method, params \\ %{}, opts \\ []) do
    capabilities =
      if opts[:elicitation],
        do: elicitation_capabilities(),
        else: %{"extensions" => %{@tasks => %{}}}

    params = Map.put_new(params, "taskId", @operation_id)
    headers = Keyword.get(opts, :headers, [{"mcp-name", params["taskId"]}])
    modern_rpc(conn, method, params, capabilities: capabilities, headers: headers)
  end

  defp modern_rpc(conn, method, params \\ %{}, opts \\ []) do
    capabilities = Keyword.get(opts, :capabilities, %{"extensions" => %{@tasks => %{}}})

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => capabilities
    }

    body = %{jsonrpc: "2.0", id: 1, method: method, params: Map.put(params, "_meta", meta)}

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", method)

    opts
    |> Keyword.get(:headers, [])
    |> Enum.reduce(conn, fn {name, value}, acc -> put_req_header(acc, name, value) end)
    |> post(~p"/api/mcp/rpc", Jason.encode!(body))
  end

  defp rpc(conn, method, params \\ %{}) do
    body = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    conn
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/mcp/rpc", Jason.encode!(body))
  end

  defp authorize(conn, raw), do: put_req_header(conn, "authorization", "Bearer " <> raw)

  defp setup_runner!(account, subject, name, opts \\ []) do
    runner = Fixtures.Runners.create_runner(account_id: account.id, name: name)

    payload = %{
      "hostname" => runner.hostname,
      "version" => runner.runner_version,
      "labels" => runner.labels,
      "enforce_signatures" => false,
      "packs" => %{"operations" => %{"version" => "1.0.0", "hash" => @hash}},
      "actions" => [action(Keyword.get(opts, :risk, "low"))]
    }

    assert {:ok, _runner} = Catalog.observe_state(runner, payload)

    for version <- Fixtures.Catalog.list_pack_versions(account.id),
        version.trust_state != :trusted do
      assert {:ok, _trusted} = Catalog.trust_pack_version(version.id, subject)
    end

    runner
  end

  defp runner_ref(runner),
    do: "#{runner.name}~#{binary_part(Crypto.hash_hex(runner.external_id), 0, 32)}"

  defp action(risk) do
    %{
      "id" => "operations.health",
      "pack_id" => "operations",
      "title" => "Check health",
      "kind" => "exec",
      "risk" => risk,
      "summary" => "Checks service health.",
      "description" => "Checks service health.",
      "side_effects" => [],
      "args" => [],
      "examples" => [],
      "search_terms" => ["health"]
    }
  end
end
