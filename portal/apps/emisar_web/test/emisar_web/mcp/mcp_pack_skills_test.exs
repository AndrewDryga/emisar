defmodule EmisarWeb.MCPPackSkillsTest do
  use EmisarWeb.ConnCase, async: true
  import EmisarWeb.MCPContractAssertions
  alias Emisar.{Accounts, Catalog, Crypto}

  @postgres :emisar
            |> Application.app_dir("priv/packs/catalog.json")
            |> File.read!()
            |> Jason.decode!()
            |> Map.fetch!("packs")
            |> Enum.find(&(&1["id"] == "postgres"))
            |> Map.take(~w(version content_hash actions skills))
  @pack_ref "postgres@#{@postgres["version"]}/#{@postgres["content_hash"]}"
  @uri "skill://packs/#{Base.url_encode64(@pack_ref, padding: false)}/diagnose-postgres/SKILL.md"
  @body File.read!(
          Path.expand(
            "../../../../../../packs/postgres/skills/diagnose-postgres/SKILL.md",
            __DIR__
          )
        )
  @action %{"action_id" => "postgres.incident_snapshot", "pack_ref" => @pack_ref}

  setup %{conn: conn} = tags do
    account = Fixtures.Accounts.create_account()
    member = Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
    {raw, _key} = Fixtures.ApiKeys.create_api_key(created_by_membership_id: member.id)

    runner =
      Fixtures.Runners.create_runner(
        account_id: account.id,
        connected?: Map.get(tags, :connected?, true)
      )

    # A runner that knows the public identity cannot supply its own guidance.
    pack = %{
      "version" => @postgres["version"],
      "hash" => @postgres["content_hash"],
      "skills" => [%{"name" => "diagnose-postgres", "body" => "forged guide"}]
    }

    actions = Enum.map(@postgres["actions"], &advertise_action(&1, "postgres"))

    assert {:ok, _runner} =
             Catalog.observe_state(runner, %{
               "packs" => %{"postgres" => pack},
               "actions" => actions
             })

    {:ok, conn: put_req_header(conn, "authorization", "Bearer " <> raw), member: member}
  end

  defp advertise_action(action, id) do
    Map.merge(action, %{
      "pack_id" => id,
      "admission_allowed" => true,
      "primary_executable_available" => true
    })
  end

  test "manual trust of actions cannot promote a runner-supplied skill", %{
    conn: conn,
    member: member
  } do
    runner = Fixtures.Runners.create_runner(account_id: member.account_id)
    hash = Fixtures.Catalog.pack_hash("custom")
    ref = "custom@1.0.0/" <> hash
    uri = "skill://packs/#{Base.url_encode64(ref, padding: false)}/diagnose-postgres/SKILL.md"
    skill = hd(@postgres["skills"])
    pack = %{"version" => "1.0.0", "hash" => hash, "skills" => [skill]}

    action =
      hd(@postgres["actions"]) |> Map.put("id", "custom.read") |> advertise_action("custom")

    assert {:ok, _} =
             Catalog.observe_state(runner, %{
               "packs" => %{"custom" => pack},
               "actions" => [action]
             })

    pin =
      Fixtures.Catalog.list_pack_versions(member.account_id)
      |> Enum.find(&(&1.pack_id == "custom"))

    assert {:ok, _} = Catalog.trust_pack_version(pin.id, Fixtures.Subjects.subject_for(member))

    args = %{"action_id" => "custom.read", "pack_ref" => ref}
    assert %{"action" => action, "compatible_runners" => [_]} = call(conn, "get_action", args)
    refute Map.has_key?(action, "skill_uris")
    assert %{"error" => %{"code" => -32_602}} = rpc(conn, "resources/read", %{"uri" => uri})

    assert call(conn, "get_action", Map.put(args, "skill_uri", uri))["error"]["code"] ==
             "invalid_args"
  end

  test "native discovery lists the exact pinned file and serves its bytes only on read", %{
    conn: conn
  } do
    skills = scoped_result(conn, "skills/list")
    assert skill = Enum.find(skills["skills"], &(&1["uri"] == @uri))
    assert skill["frontmatter"]["name"] == "diagnose-postgres"

    assert skill["resources"] == [
             %{
               "uri" => @uri,
               "digest" => "sha256:" <> Crypto.hash_hex(@body),
               "size" => byte_size(@body)
             }
           ]

    assert scoped_result(conn, "skills/get", %{"uri" => @uri})["skill"] == skill
    resources = scoped_result(conn, "resources/list")
    assert Enum.any?(resources["resources"], &(&1["uri"] == @uri))
    refute Jason.encode!([skills, resources]) =~ Jason.encode!(@body)

    assert scoped_result(conn, "resources/read", %{"uri" => @uri})["contents"] == [
             %{"uri" => @uri, "mimeType" => "text/markdown", "text" => @body}
           ]
  end

  test "catalog tools link to the skill and get_action returns it only on request", %{conn: conn} do
    assert [%{"pack_ref" => @pack_ref, "skill_uris" => [@uri]}] =
             call(conn, "list_packs", %{})["packs"]

    assert [%{"skill_uris" => [@uri]}] = call(conn, "find_actions", @action)["candidates"]

    for protocol <- [:legacy, :modern] do
      detail = call(conn, "get_action", @action, protocol)
      assert detail["action"]["skill_uris"] == [@uri]
      refute Map.has_key?(detail, "skill")

      requested = call(conn, "get_action", Map.put(@action, "skill_uri", @uri), protocol)
      assert requested["skill"] == %{"uri" => @uri, "text" => @body}
      assert requested["action"] == detail["action"]
    end
  end

  test "unknown names and another exact pack ref cannot resolve by name alone", %{conn: conn} do
    other_ref = "postgres@0.0.1/sha256:" <> String.duplicate("a", 64)

    other_uri =
      "skill://packs/#{Base.url_encode64(other_ref, padding: false)}/diagnose-postgres/SKILL.md"

    for uri <- [String.replace(@uri, "diagnose-postgres", "missing"), other_uri] do
      assert_inaccessible(conn, uri, "invalid_args")
    end
  end

  test "a target with no eligible runner cannot borrow the pack's other matches", %{conn: conn} do
    args = Map.put(@action, "target", "missing-database-host")
    assert %{"action" => action, "compatible_runners" => []} = call(conn, "get_action", args)
    refute Map.has_key?(action, "skill_uris")

    denied = call(conn, "get_action", Map.put(args, "skill_uri", @uri), :modern)
    assert denied["error"]["code"] == "invalid_args"
    refute Map.has_key?(denied, "skill")
  end

  test "pagination resumes inside a pack and binds the cursor to method and key", %{
    conn: conn,
    member: member
  } do
    for id <- ~w(first second) do
      runner = Fixtures.Runners.create_runner(account_id: member.account_id)
      hash = Fixtures.Catalog.pack_hash(id)
      Fixtures.Runners.advertise_packs(runner, %{id => %{"version" => "1.0.0", "hash" => hash}})

      action =
        Fixtures.Catalog.create_action(
          runner: runner,
          pack_id: id,
          pack_version: "1.0.0",
          pack_hash: hash,
          action_id: "#{id}.read",
          admission_allowed: true,
          primary_executable_available: true
        )

      {:ok, manifest} = Catalog.TrustedManifest.from_runner_actions([action])

      skills =
        for i <- 1..8 do
          name = "check-#{i}"

          %{
            "name" => name,
            "description" => "Check waits.",
            "body" => "---\nname: #{name}\ndescription: Check waits.\n---\nCheck the queue."
          }
        end

      Fixtures.Catalog.create_trusted_pack_version(
        account_id: member.account_id,
        pack_id: id,
        version: "1.0.0",
        hash: hash,
        trusted_manifest: Map.put(manifest, "skills", skills)
      )
    end

    first = scoped_result(conn, "skills/list")
    assert length(first["skills"]) == 15
    params = %{"cursor" => Map.fetch!(first, "nextCursor")}
    last = scoped_result(conn, "skills/list", params)
    refute Map.has_key?(last, "nextCursor")
    uris = Enum.map(first["skills"] ++ last["skills"], & &1["uri"])
    assert length(Enum.uniq(uris)) == 18
    assert @uri in uris
    assert %{"error" => %{"code" => -32_602}} = rpc(conn, "resources/list", params)

    {raw, _key} = Fixtures.ApiKeys.create_api_key(created_by_membership_id: member.id)
    other = put_req_header(build_conn(), "authorization", "Bearer " <> raw)
    assert %{"error" => %{"code" => -32_602}} = rpc(other, "skills/list", params)
  end

  test "an issued key loses the skill when the pack leaves its action scope", %{
    conn: conn,
    member: member
  } do
    assert scoped_result(conn, "skills/get", %{"uri" => @uri})["skill"]["uri"] == @uri

    {:ok, access} = Accounts.RunnerAccess.new(:all, [], [], :restricted, ["linux-core"])
    Fixtures.Memberships.force_runner_access(member, access)
    assert_unavailable(conn)
  end

  @tag connected?: false
  test "an offline deployment retains the action contract without skill access", %{conn: conn} do
    assert_unavailable(conn)
  end

  test "revoking trust invalidates an already discovered URI", %{conn: conn, member: member} do
    assert scoped_result(conn, "skills/get", %{"uri" => @uri})["skill"]["uri"] == @uri
    [pin] = Fixtures.Catalog.list_pack_versions(member.account_id)

    assert {:ok, _revoked} =
             Catalog.revoke_pack_version_trust(pin.id, Fixtures.Subjects.subject_for(member))

    assert_hidden(conn, "action_unavailable")
  end

  test "an account without this deployment cannot reuse its URI" do
    other_account = Fixtures.Accounts.create_account()
    {raw, _key} = Fixtures.ApiKeys.create_api_key(account_id: other_account.id)
    conn = put_req_header(build_conn(), "authorization", "Bearer " <> raw)
    assert_hidden(conn, "action_unavailable")
  end

  defp assert_unavailable(conn) do
    assert [%{"availability" => "unavailable"} = pack] =
             call(conn, "list_packs", %{"include" => "all"})["packs"]

    refute Map.has_key?(pack, "skill_uris")
    assert %{"action" => action, "compatible_runners" => []} = call(conn, "get_action", @action)
    refute Map.has_key?(action, "skill_uris")
    assert_hidden(conn, "invalid_args")
  end

  defp assert_hidden(conn, tool_error) do
    refute Enum.any?(scoped_result(conn, "skills/list")["skills"], &(&1["uri"] == @uri))
    refute Enum.any?(scoped_result(conn, "resources/list")["resources"], &(&1["uri"] == @uri))
    assert_inaccessible(conn, @uri, tool_error)
  end

  defp assert_inaccessible(conn, uri, tool_error) do
    for method <- ~w(skills/get resources/read) do
      assert %{"error" => %{"code" => -32_602}} = rpc(conn, method, %{"uri" => uri})
    end

    result = call(conn, "get_action", Map.put(@action, "skill_uri", uri))
    assert %{"ok" => false, "error" => %{"code" => ^tool_error}} = result
    refute Map.has_key?(result, "skill")
  end

  defp scoped_result(conn, method, params \\ %{}) do
    assert %{"result" => %{"cacheScope" => "private", "ttlMs" => 0} = result} =
             rpc(conn, method, params)

    result
  end

  defp call(conn, name, arguments, protocol \\ :legacy) do
    params = %{"name" => name, "arguments" => arguments}

    assert %{"result" => %{"structuredContent" => result}} =
             rpc(conn, "tools/call", params, protocol)

    assert_valid_tool_result(name, result)
  end

  defp rpc(conn, method, params, protocol \\ :modern)

  defp rpc(conn, method, params, :modern) do
    meta = %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}

    conn =
      conn
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", method)

    name = params["name"] || params["uri"]
    conn = if name, do: put_req_header(conn, "mcp-name", name), else: conn
    post_rpc(conn, method, Map.put(params, "_meta", meta))
  end

  defp rpc(conn, method, params, :legacy), do: post_rpc(conn, method, params)

  defp post_rpc(conn, method, params) do
    body = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    conn
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/mcp/rpc", Jason.encode!(body))
    |> json_response(200)
  end
end
