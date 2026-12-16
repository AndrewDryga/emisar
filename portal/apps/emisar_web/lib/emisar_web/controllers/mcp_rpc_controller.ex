defmodule EmisarWeb.MCPRPCController do
  @moduledoc """
  MCP-over-HTTP — JSON-RPC 2.0 on a single POST endpoint at
  `/api/mcp/rpc`. The canonical MCP server implementation.

  ## Methods implemented

    * `initialize`        — legacy handshake: capabilities + protocolVersion +
                            serverInfo (2025-11-25 / 2025-06-18 clients)
    * `server/discover`   — supported versions + capabilities (2026-07-28)
    * `ping`              — `{}` (legacy revisions)
    * `tools/list`        — the fixed tool catalog compiled from the normative
                            MCP schema registry
    * `tools/call`        — route to one of the MCP tools; result is
                            `{content, isError}` plus `structuredContent`,
                            or a task (2026-07-28, tasks extension)
    * `tasks/get`, `tasks/update`, `tasks/cancel` — the tasks extension, for
                            clients that declare it (`MCP.TaskTools`)
    * `skills/list`, `skills/get`, `resources/list`, `resources/read`,
      `resources/templates/list` — the skills extension (`MCP.SkillTools`)
    * `notifications/*`   — no reply; `notifications/cancelled` cancels the
                            caller's in-flight request, and a notification
                            method sent as a request is `-32601`

  Anything else → JSON-RPC `-32601 method not found`. Parse errors →
  `-32700`. Auth failures → JSON-RPC `-32001 unauthorized`.

  ## Streamable HTTP transport

  This is a stateless, JSON-only Streamable-HTTP **dual-era** server: POST
  handles JSON-RPC; a GET (SSE stream) and a DELETE (session termination) are
  answered `405 Method Not Allowed` — we offer neither. A request that declares
  the 2026-07-28 revision in `params._meta` is served with modern semantics
  (`resultType`, result `_meta` serverInfo, `ttlMs`/`cacheScope` on the
  catalog, strict `Mcp-Method`/`Mcp-Name` header validation → `-32020`,
  unsupported version → `-32022`, unknown method → HTTP 404); an `initialize`
  handshake selects the negotiated legacy revision, byte-identical to before.
  Transport conformance is enforced before dispatch (pure predicates live in
  `MCP.Transport`): a cross-origin browser `Origin` is `403`, a non-JSON
  `Content-Type` is `415`, an `Accept` that can't take `application/json` is
  `406`, and an unsupported `MCP-Protocol-Version` header on a post-initialize
  request is `400`.

  ## Stdio bridge

  `mcp/main.go` is a thin transport shim that reads stdio JSON-RPC,
  forwards the same JSON body to this endpoint, and writes the JSON-RPC
  response back to stdout. All MCP shaping (tool descriptors, content
  blocks, and fixed tools) lives in this controller and the `MCP.*Tools`
  modules it delegates to.
  """

  use EmisarWeb, :controller
  alias Emisar.{ApiKeys, Billing, Compat, MCPOperations}
  alias Emisar.RawJSON
  alias EmisarWeb.AppVersion
  alias EmisarWeb.MCP.{ActionTools, AttestationTransport, Auth, BoundaryResponse, Cancellation}
  alias EmisarWeb.MCP.{CatalogTools, RecoveryTools, RunbookTools, SkillTools, TaskTools}
  alias EmisarWeb.MCP.ClientMetadata
  alias EmisarWeb.MCP.{InputContract, Instructions, ResponseBudget, SchemaRegistry}
  alias EmisarWeb.MCP.Transport
  alias EmisarWeb.MCP.ValidationError

  # 2026-07-28 clients declare their version per-request in `_meta` (no
  # handshake); `initialize` negotiates only the legacy revisions.
  @modern_protocol_version "2026-07-28"
  @latest_legacy_protocol_version "2025-11-25"
  @legacy_protocol_versions [@latest_legacy_protocol_version, "2025-06-18"]
  @supported_protocol_versions [@modern_protocol_version | @legacy_protocol_versions]
  # The modern revision removed `initialize` and `ping`. `initialize` is served
  # before this check and always negotiates a legacy revision; any other
  # 2026-07-28 request outside this set is `-32601` with HTTP 404.
  @modern_methods ~w(
    server/discover tools/list tools/call tasks/get tasks/update tasks/cancel
    skills/list skills/get resources/list resources/read resources/templates/list
  )
  @task_methods ~w(tasks/get tasks/update tasks/cancel)
  @skill_methods ~w(skills/list skills/get resources/list resources/read resources/templates/list)
  # A task-capable client gets a task once the runs are still unfinished after
  # this short inline wait, so a quick read still answers in the call itself.
  @task_inline_wait_ms 5_000
  @server_name "emisar"
  @operation_id ~r/\Aop_[0-7][0-9A-HJKMNP-TV-Z]{25}\z/

  # Two limits, as in front of SCIM. The per-key one is the real budget, but it
  # buckets what the caller PRESENTS, and a made-up key parses as well as a real
  # one, so rotating keys bought a fresh allowance every time. This per-address
  # cap sits in front, before any parsing or authentication, and bounds that;
  # it is far above what the agents behind one address send.
  plug EmisarWeb.Plugs.RateLimit,
    bucket: "mcp_ip",
    limit: 1_200,
    window_ms: 60_000,
    by: :ip,
    on_reject: {EmisarWeb.MCP.BoundaryResponse, :rate_limited}

  # A leaked key is the abuse vector — cap per key (falls back to IP for
  # unauthenticated hammering). 300/min is generous for a real AI agent.
  plug EmisarWeb.Plugs.RateLimit,
    bucket: "mcp",
    limit: 300,
    window_ms: 60_000,
    by: :bearer,
    on_reject: {EmisarWeb.MCP.BoundaryResponse, :rate_limited}

  # Transport conformance runs before auth: an out-of-spec frame is rejected at
  # the HTTP layer regardless of the bearer. `:handle` (POST) alone negotiates a
  # body; GET/DELETE fall straight through to their 405 actions.
  plug :validate_origin
  plug :validate_content_type when action == :handle
  plug :validate_accept when action == :handle
  plug :validate_protocol_version when action == :handle
  plug :validate_exact_json when action == :handle

  plug :authenticate when action == :handle
  plug :limit_workspace_calls when action == :handle
  plug :put_client_metadata when action == :handle

  # POST /api/mcp/rpc
  #
  # The envelope comes from the JSON body alone — the same body the exact-JSON
  # gate parsed and the operation id hashes. Phoenix's action params also merge
  # the query string, which would let `method`, `id` or `params` bypass both.
  def handle(conn, _params), do: handle_envelope(conn, conn.body_params)

  defp handle_envelope(conn, %{"jsonrpc" => "2.0", "method" => method} = req)
       when is_binary(method) do
    case envelope_kind(req) do
      {:request, id} -> handle_message(conn, :request, method, Map.get(req, "params"), id)
      :notification -> handle_message(conn, :notification, method, Map.get(req, "params"), nil)
      :invalid -> invalid_request(conn)
    end
  end

  defp handle_envelope(conn, _bad_request), do: invalid_request(conn)

  defp handle_message(conn, :request, "notifications/" <> _ = method, _raw_params, id) do
    respond(conn, :request, id, {:error, -32601, "method not found", method})
  end

  defp handle_message(conn, :notification, "notifications/" <> _ = method, raw_params, _id) do
    case params_map(raw_params) do
      {:ok, params} ->
        result = Cancellation.track(conn, method, &dispatch(&1, method, params))
        respond(conn, :notification, nil, result)

      :error ->
        send_resp(conn, 202, "")
    end
  end

  defp handle_message(conn, :notification, _method, _raw_params, _id),
    do: send_resp(conn, 202, "")

  defp handle_message(conn, :request, method, raw_params, id) do
    case params_map(raw_params) do
      {:ok, params} ->
        case request_era(conn, method, params) do
          {:serve, conn} ->
            conn = maybe_acknowledge_rotation(conn)
            result = Cancellation.track(conn, method, &dispatch(&1, method, params))
            respond(conn, :request, id, decorate_result(conn, result))

          {:reject, status, code, message, data} ->
            reject_request(conn, status, id, code, message, data)
        end

      :error ->
        respond_invalid_params(conn, method, id)
    end
  end

  # -- 2026-07-28 request era -----------------------------------------
  #
  # A dual-era server selects semantics from how the request opens: modern
  # per-request `_meta` → stateless 2026-07-28 handling; an `initialize`
  # handshake → the negotiated legacy revision. Everything below rejects with
  # the modern error codes (`-32020` HeaderMismatch, `-32022`
  # UnsupportedProtocolVersion) so a probing dual-era client recognizes a
  # modern server instead of falling back to `initialize`.

  defp request_era(conn, "initialize", _params), do: {:serve, conn}

  # `server/discover` is the version probe, so it answers regardless of header
  # conformance — a stdio client relayed through the header-less bridge must be
  # able to learn our versions before deciding what to speak. Enforcement
  # applies from the first real method on.
  defp request_era(conn, "server/discover", params) do
    case Transport.meta_protocol_version(params) do
      @modern_protocol_version -> {:serve, assign(conn, :mcp_modern_request, true)}
      _version -> {:serve, conn}
    end
  end

  defp request_era(conn, method, params) do
    case duplicated_routing_header(conn) do
      nil -> request_era_for(conn, method, params)
      name -> {:reject, :bad_request, -32_020, "Header mismatch: duplicate #{name} header.", nil}
    end
  end

  # Mcp-Method / Mcp-Name are singletons the modern era routes on; a duplicate
  # is ambiguous (intermediaries may pick different copies), so it fails closed
  # here the way duplicate Authorization already does at this boundary. The
  # protocol-version header's own duplicate rejection lives in
  # `Transport.acceptable_protocol_version?/2`.
  defp duplicated_routing_header(conn) do
    Enum.find(~w(mcp-method mcp-name), &match?([_, _ | _], get_req_header(conn, &1)))
  end

  defp request_era_for(conn, method, params) do
    header_version = List.first(get_req_header(conn, "mcp-protocol-version"))

    case Transport.meta_protocol_version(params) do
      @modern_protocol_version ->
        validate_modern_request(conn, method, params, header_version)

      nil when header_version == @modern_protocol_version ->
        {:reject, :bad_request, -32_020,
         "Header mismatch: an MCP-Protocol-Version #{@modern_protocol_version} header requires the matching _meta protocol version.",
         nil}

      nil ->
        {:serve, conn}

      version when version in @legacy_protocol_versions ->
        {:serve, conn}

      version ->
        {:reject, :bad_request, -32_022, "Unsupported protocol version",
         %{supported: @supported_protocol_versions, requested: version}}
    end
  end

  defp validate_modern_request(conn, method, params, header_version) do
    cond do
      header_version != @modern_protocol_version ->
        {:reject, :bad_request, -32_020,
         "Header mismatch: the MCP-Protocol-Version header must be present and match the _meta protocol version.",
         nil}

      List.first(get_req_header(conn, "mcp-method")) != method ->
        {:reject, :bad_request, -32_020,
         "Header mismatch: the Mcp-Method header must be present and match the request method.",
         nil}

      method == "tools/call" and
          not Transport.mcp_name_matches?(get_req_header(conn, "mcp-name"), params["name"]) ->
        {:reject, :bad_request, -32_020,
         "Header mismatch: the Mcp-Name header must be present and match params.name on tools/call.",
         nil}

      method in @task_methods and
          not Transport.mcp_name_matches_if_present?(
            get_req_header(conn, "mcp-name"),
            params["taskId"]
          ) ->
        {:reject, :bad_request, -32_020,
         "Header mismatch: the Mcp-Name header must match params.taskId.", nil}

      method == "resources/read" and
          not Transport.mcp_name_matches_if_present?(
            get_req_header(conn, "mcp-name"),
            params["uri"]
          ) ->
        {:reject, :bad_request, -32_020,
         "Header mismatch: the Mcp-Name header must match params.uri on resources/read.", nil}

      method not in @modern_methods ->
        {:reject, :not_found, -32_601, "method not found", method}

      # The tasks extension answers only a client that declares it on the
      # request itself.
      method in @task_methods and
          not Transport.declares_extension?(params, TaskTools.extension()) ->
        {:reject, :bad_request, -32_021, "Missing required client capability",
         %{requiredCapabilities: %{extensions: %{TaskTools.extension() => %{}}}}}

      true ->
        {:serve, assign(conn, :mcp_modern_request, true)}
    end
  end

  defp reject_request(conn, status, id, code, message, data) do
    error = %{code: code, message: message}
    error = if data, do: Map.put(error, :data, data), else: error

    conn
    |> put_status(status)
    |> json(%{jsonrpc: "2.0", id: id, error: error})
  end

  # Modern results carry the fields the 2026-07-28 revision requires on every
  # result; legacy results stay byte-identical. A task keeps its "task" type.
  defp decorate_result(%{assigns: %{mcp_modern_request: true}}, {:ok, result}) do
    {:ok,
     result
     |> Map.put_new(:resultType, "complete")
     |> Map.put(:_meta, %{"io.modelcontextprotocol/serverInfo" => server_info()})}
  end

  defp decorate_result(_conn, result), do: result

  defp respond(conn, :notification, _id, _result), do: send_resp(conn, 202, "")
  defp respond(conn, :request, _id, :cancelled), do: send_resp(conn, 204, "")

  defp respond(conn, :request, id, {:ok, result}) do
    send_bounded_frame(conn, %{jsonrpc: "2.0", id: id, result: result}, result)
  end

  defp respond(conn, :request, id, {:error, code, message}) do
    send_bounded_frame(conn, %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}})
  end

  defp respond(conn, :request, id, {:error, code, message, data}) do
    send_bounded_frame(conn, %{
      jsonrpc: "2.0",
      id: id,
      error: %{code: code, message: message, data: data}
    })
  end

  defp invalid_request(conn) do
    conn
    |> put_status(:bad_request)
    |> json(%{jsonrpc: "2.0", id: nil, error: %{code: -32600, message: "invalid request"}})
  end

  defp envelope_kind(req) do
    if Map.has_key?(req, "id") do
      case req["id"] do
        id when is_binary(id) or is_integer(id) ->
          if ResponseBudget.valid_request_id?(id), do: {:request, id}, else: :invalid

        _invalid_id ->
          :invalid
      end
    else
      :notification
    end
  end

  # GET /api/mcp/rpc — a Streamable-HTTP client opens an SSE stream here; this
  # stateless server offers none, so the spec's answer is 405.
  def reject_stream(conn, _params), do: method_not_allowed(conn)

  # DELETE /api/mcp/rpc — session termination; this stateless server issues no
  # durable session to terminate, so 405 per the spec.
  def reject_termination(conn, _params), do: method_not_allowed(conn)

  defp method_not_allowed(conn) do
    conn
    |> put_resp_header("allow", "POST")
    |> put_status(:method_not_allowed)
    |> json(%{
      error:
        "The MCP endpoint only accepts POST — this stateless server offers no SSE stream (GET) or session termination (DELETE)."
    })
  end

  defp validate_exact_json(%{assigns: %{raw_body: raw_body}} = conn, _opts) do
    case RawJSON.parse(raw_body) do
      {:ok, tree} ->
        case AttestationTransport.read(
               tree,
               get_req_header(conn, "emisar-attestation"),
               byte_size(raw_body)
             ) do
          {:ok, carrier} ->
            conn |> assign(:mcp_json_tree, tree) |> assign(:mcp_attestation, carrier)

          :error ->
            BoundaryResponse.send_error(
              conn,
              :bad_request,
              -32_602,
              "Invalid attestation transport"
            )
        end

      {:error, _reason} ->
        BoundaryResponse.send_error(conn, :bad_request, -32_700, "Parse error",
          inspect_body: false
        )
    end
  end

  defp validate_exact_json(conn, _opts) do
    BoundaryResponse.send_error(conn, :bad_request, -32_700, "Parse error", inspect_body: false)
  end

  # -- Method dispatch ------------------------------------------------

  defp dispatch(conn, "initialize", params) do
    capture_client_info(conn, params)

    with :ok <- enforce_bridge_version(conn) do
      {:ok,
       %{
         protocolVersion: negotiated_protocol_version(params),
         serverInfo: server_info(),
         capabilities: capabilities(),
         instructions: instructions(conn)
       }}
    end
  end

  # 2026-07-28 discovery — the modern replacement for `initialize`: same
  # identity/capability payload, plus the version list a client picks from.
  # Like `initialize` it is not gated on key kind; it reveals nothing a key
  # holder couldn't learn from the handshake.
  defp dispatch(conn, "server/discover", _params) do
    with :ok <- enforce_bridge_version(conn) do
      {:ok,
       put_catalog_cache_fields(conn, %{
         supportedVersions: @supported_protocol_versions,
         capabilities: discover_capabilities(conn),
         instructions: instructions(conn)
       })}
    end
  end

  defp dispatch(_conn, "ping", _params), do: {:ok, %{}}

  defp dispatch(conn, "tools/list", _params) do
    with :ok <- require_mcp_key(conn) do
      {:ok, put_catalog_cache_fields(conn, %{tools: SchemaRegistry.tools()})}
    end
  end

  defp dispatch(%{assigns: %{mcp_modern_request: true}} = conn, method, params)
       when method in @task_methods do
    with :ok <- require_mcp_key(conn) do
      case method do
        "tasks/get" -> TaskTools.get(conn, params)
        "tasks/update" -> TaskTools.update(conn, params)
        "tasks/cancel" -> TaskTools.cancel(conn, params)
      end
    end
  end

  defp dispatch(%{assigns: %{mcp_modern_request: true}} = conn, method, params)
       when method in @skill_methods do
    with :ok <- require_mcp_key(conn) do
      case method do
        "skills/list" -> SkillTools.list(conn, params)
        "skills/get" -> SkillTools.get(conn, params)
        "resources/list" -> SkillTools.list_resources(conn, params)
        "resources/read" -> SkillTools.read(conn, params)
        "resources/templates/list" -> SkillTools.list_resource_templates(params)
      end
    end
  end

  defp dispatch(conn, "tools/call", params) do
    conn = assign(conn, :mcp_task_params, task_params(conn, params))
    name = Map.get(params, "name", "")
    args = Map.get(params, "arguments", %{})

    cond do
      name == "" ->
        invalid_tool_call(conn, name, "missing tool name",
          issues: [ValidationError.issue([:name], :required)]
        )

      not is_binary(name) ->
        invalid_tool_call(conn, name, "tool name must be a string",
          issues: [ValidationError.issue([:name], :type)]
        )

      name in SchemaRegistry.tool_names() ->
        with :ok <- require_mcp_key(conn) do
          case validate_tool_input(conn, name, args) do
            {:ok, validated_args} -> dispatch_tool(conn, name, validated_args)
            {:invalid, result} -> result
          end
        end

      true ->
        # Gate on the key kind first: a wrong-kind key must get "wrong key kind"
        # rather than learning the fixed tool count from the unknown-tool reply.
        with :ok <- require_mcp_key(conn) do
          :ok = ValidationError.log_unknown_tool(conn, name)

          fixed_tool_result(
            conn,
            name,
            %{
              ok: false,
              error: %{
                code: "unknown_tool",
                message:
                  "Unknown tool. Emisar exposes only its #{SchemaRegistry.tool_count()} fixed API tools; " <>
                    "an action id like 'postgres.restart' is not a tool. Discover with find_actions/get_action, then dispatch via run_action.",
                retryable: false
              },
              dispatch_started: false
            },
            true
          )
        end
    end
  end

  defp dispatch(conn, "notifications/cancelled", _params) do
    :ok = Cancellation.cancel(conn)
    :no_reply
  end

  defp dispatch(_conn, "notifications/" <> _, _params), do: :no_reply

  defp dispatch(_conn, method, _params),
    do: {:error, -32601, "method not found", method}

  defp dispatch_tool(conn, "run_action", args), do: handle_run_action(conn, args)

  defp dispatch_tool(conn, name, args)
       when name in ~w(list_packs list_runners find_actions get_action),
       do: handle_catalog_tool(conn, name, args)

  defp dispatch_tool(conn, name, args)
       when name in ~w(
              list_runbooks get_runbook execute_runbook create_runbook_draft
              update_runbook_draft
            ),
       do: handle_runbook_tool(conn, name, args)

  defp dispatch_tool(conn, name, args)
       when name in ~w(get_operation wait_for_run recent_runs cancel_run),
       do: handle_recovery_tool(conn, name, args)

  defp validate_tool_input(conn, name, args) do
    case InputContract.validate(name, args) do
      {:ok, validated_args} ->
        {:ok, validated_args}

      {:error, issues} ->
        {:invalid,
         fixed_tool_result(
           conn,
           name,
           ValidationError.payload(
             "Tool arguments do not match the tool's input schema or argument rules.",
             stage: :arguments,
             issues: issues
           ),
           true
         )}
    end
  end

  defp params_map(nil), do: {:ok, %{}}
  defp params_map(%{} = params), do: {:ok, params}
  defp params_map(_), do: :error

  # -- Tool call ------------------------------------------------------

  defp handle_catalog_tool(conn, name, args) do
    case CatalogTools.call(conn, name, args) do
      {:ok, payload} -> fixed_tool_result(conn, name, payload, false)
      {:error, payload} -> fixed_tool_result(conn, name, payload, true)
    end
  end

  defp fixed_tool_result(conn, tool, payload, is_error) do
    :ok = ValidationError.log(conn, tool, payload)
    {:ok, ResponseBudget.fixed_result(payload, is_error)}
  end

  defp invalid_tool_call(conn, tool, message, opts) do
    details = ValidationError.details(Keyword.put(opts, :stage, :tool_call))
    :ok = ValidationError.log_details(conn, tool, details)
    {:error, -32602, message, details}
  end

  defp respond_invalid_params(conn, "tools/call", id) do
    result =
      invalid_tool_call(conn, "unknown", "params must be an object",
        issues: [ValidationError.issue([], :type)]
      )

    respond(conn, :request, id, result)
  end

  defp respond_invalid_params(conn, _method, id) do
    json(conn, %{
      jsonrpc: "2.0",
      id: id,
      error: %{code: -32602, message: "params must be an object"}
    })
  end

  defp send_bounded_frame(conn, frame, result \\ nil) do
    case ResponseBudget.encode_frame(frame) do
      {:ok, body} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, body)

      {:error, :response_too_large} ->
        send_response_too_large(conn, frame.id, result)
    end
  end

  defp send_response_too_large(conn, id, result) do
    data = response_recovery_data(result)

    frame = %{
      jsonrpc: "2.0",
      id: id,
      error: %{
        code: -32_603,
        message: "Response exceeds the MCP transport limit; retry reads with a lower limit.",
        data: data
      }
    }

    {:ok, body} = ResponseBudget.encode_frame(frame)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end

  defp response_recovery_data(%{structuredContent: %{operation_id: operation_id}})
       when is_binary(operation_id) do
    %{
      operation_id: operation_id,
      next: %{tool: "get_operation", arguments: %{operation_id: operation_id}}
    }
  end

  # A finished task carries the run_action result one level down.
  defp response_recovery_data(%{taskId: operation_id, result: %{}})
       when is_binary(operation_id) do
    %{
      operation_id: operation_id,
      next: %{tool: "get_operation", arguments: %{operation_id: operation_id}}
    }
  end

  defp response_recovery_data(_result), do: %{}

  defp handle_run_action(conn, args) do
    case RawJSON.tool_call(conn.assigns.raw_body) do
      {:ok, %{name: "run_action", action_args: args_raw}} ->
        dispatch_run_action(conn, args, args_raw)

      _ ->
        fixed_tool_result(
          conn,
          "run_action",
          ValidationError.payload("run_action arguments are malformed.",
            stage: :tool_call,
            issues: [ValidationError.issue([:arguments], :schema)]
          ),
          true
        )
    end
  end

  defp dispatch_run_action(conn, args, args_raw) do
    case mutation_operation_id(conn) do
      operation_id when is_binary(operation_id) ->
        case ActionTools.call(
               conn,
               args,
               args_raw,
               operation_id,
               conn.assigns.mcp_attestation,
               run_action_wait_cap(conn)
             ) do
          {:ok, payload} -> run_action_result(conn, payload)
          {:error, payload} -> fixed_tool_result(conn, "run_action", payload, true)
          :cancelled -> :cancelled
        end

      _ ->
        fixed_tool_result(conn, "run_action", invalid_operation_payload(), true)
    end
  end

  # -- Tasks extension -----------------------------------------------
  #
  # Only a 2026-07-28 `tools/call` that declares the extension in its own
  # per-request capabilities can receive a task; every other caller keeps the
  # plain result, byte for byte.

  defp task_params(%{assigns: %{mcp_modern_request: true}}, params) do
    if Transport.declares_extension?(params, TaskTools.extension()), do: params
  end

  defp task_params(_conn, _params), do: nil

  defp run_action_wait_cap(%{assigns: %{mcp_task_params: %{}}}), do: @task_inline_wait_ms
  defp run_action_wait_cap(_conn), do: nil

  defp run_action_result(%{assigns: %{mcp_task_params: %{} = params}} = conn, payload) do
    with true <- TaskTools.unfinished?(payload),
         {:ok, task} <- TaskTools.create(conn, payload.operation_id, params) do
      {:ok, task}
    else
      _plain_result -> fixed_tool_result(conn, "run_action", payload, false)
    end
  end

  defp run_action_result(conn, payload), do: fixed_tool_result(conn, "run_action", payload, false)

  defp handle_runbook_tool(conn, name, args)
       when name in ~w(
              execute_runbook create_runbook_draft update_runbook_draft
            ) do
    case mutation_operation_id(conn) do
      operation_id when is_binary(operation_id) ->
        runbook_tool_result(conn, name, args, operation_id)

      _ ->
        fixed_tool_result(conn, name, invalid_operation_payload(), true)
    end
  end

  defp handle_runbook_tool(conn, name, args), do: runbook_tool_result(conn, name, args, nil)

  defp runbook_tool_result(conn, name, args, operation_id) do
    case RunbookTools.call(conn, name, args, operation_id) do
      {:ok, payload} -> fixed_tool_result(conn, name, payload, false)
      {:error, payload} -> fixed_tool_result(conn, name, payload, true)
    end
  end

  # One stable message for a missing/invalid transport-owned operation_id —
  # the wording that also stops a model from re-editing valid args in a loop.
  defp invalid_operation_payload do
    %{
      ok: false,
      error: %{
        code: "invalid_operation",
        message:
          "This mutation requires one transport-owned operation_id. If your args match the schema, this is a bridge/transport fault, not an argument error — report it to the operator; do not re-edit valid args or retry in a loop.",
        retryable: false
      },
      dispatch_started: false
    }
  end

  defp mutation_operation_id(conn) do
    case get_req_header(conn, "emisar-operation-id") do
      [operation_id] when is_binary(operation_id) ->
        if Regex.match?(@operation_id, operation_id), do: operation_id

      [] ->
        MCPOperations.operation_id(conn.assigns.raw_body, conn.assigns.current_subject)

      _multiple ->
        nil
    end
  end

  defp handle_recovery_tool(conn, name, args) do
    case RecoveryTools.call(conn, name, args) do
      {:ok, payload} -> fixed_tool_result(conn, name, payload, false)
      {:error, payload} -> fixed_tool_result(conn, name, payload, true)
      :cancelled -> :cancelled
    end
  end

  # -- Streamable HTTP transport --------------------------------------
  #
  # HTTP-layer conformance (pure decisions in `MCP.Transport`). Each rejection
  # halts with the spec-correct status and a small JSON body so an MCP client
  # sees a clear reason rather than a framework error page.

  defp validate_origin(conn, _opts) do
    if Transport.allowed_origin?(get_req_header(conn, "origin"), EmisarWeb.Endpoint.url()) do
      conn
    else
      reject(conn, :forbidden, "Cross-origin request rejected.")
    end
  end

  defp validate_content_type(conn, _opts) do
    if Transport.json_content_type?(get_req_header(conn, "content-type")) do
      conn
    else
      reject(conn, :unsupported_media_type, "Content-Type must be application/json.")
    end
  end

  defp validate_accept(conn, _opts) do
    if Transport.accepts_json?(get_req_header(conn, "accept")) do
      conn
    else
      reject(
        conn,
        :not_acceptable,
        "This endpoint returns application/json; the Accept header must allow it."
      )
    end
  end

  # The `initialize` request negotiates the protocol version in its body, so its
  # header isn't validated; every later request carrying an unsupported header is
  # 400 per the spec. The rejection is the modern `-32022`
  # UnsupportedProtocolVersionError naming the supported set, so a client on a
  # future revision retries with one of ours instead of treating us as legacy.
  defp validate_protocol_version(conn, _opts) do
    cond do
      conn.body_params["method"] == "initialize" ->
        conn

      Transport.acceptable_protocol_version?(
        get_req_header(conn, "mcp-protocol-version"),
        @supported_protocol_versions
      ) ->
        conn

      true ->
        requested = List.first(get_req_header(conn, "mcp-protocol-version"))

        BoundaryResponse.send_error(
          conn,
          :bad_request,
          -32_022,
          "Unsupported MCP-Protocol-Version header.",
          data: %{supported: @supported_protocol_versions, requested: requested}
        )
    end
  end

  defp reject(conn, status, message) do
    BoundaryResponse.send_error(conn, status, -32_600, message)
  end

  # -- Auth -----------------------------------------------------------
  #
  # Bearer resolution (emk- static keys + emo- OAuth tokens) and the
  # RFC 9728 WWW-Authenticate challenge live in the shared `MCP.Auth`;
  # here we only shape the JSON-RPC 401 envelope.

  defp authenticate(conn, _opts) do
    case Auth.authenticate(conn) do
      {:ok, conn} ->
        conn

      {:error, conn} ->
        BoundaryResponse.send_error(conn, :unauthorized, -32_001, "unauthorized")
    end
  end

  # The per-key cap above multiplies with headcount, so every key in a
  # workspace also draws on one allowance sized by the runners it pays for.
  defp limit_workspace_calls(conn, _opts) do
    case Billing.check_mcp_call(conn.assigns.current_subject.account) do
      :ok ->
        conn

      {:error, :rate_limited, retry_after} ->
        BoundaryResponse.workspace_rate_limited(conn, retry_after)
    end
  end

  # Self-reported MCP client metadata (Emisar-Client-Metadata header): validated
  # here, then stamped onto the authenticated subject's request context so the
  # dispatch snapshots it onto the run for audit/SIEM correlation. Untrusted
  # enrichment — malformed input fails the request closed (never a partial
  # snapshot); it is never an authorization/policy/approval input.
  defp put_client_metadata(conn, _opts) do
    case ClientMetadata.parse(get_req_header(conn, "emisar-client-metadata")) do
      {:ok, metadata} ->
        subject = conn.assigns.current_subject
        context = %{subject.context | mcp_client_metadata: metadata}
        assign(conn, :current_subject, %{subject | context: context})

      {:error, message} ->
        BoundaryResponse.send_error(conn, :ok, -32_602, message)
    end
  end

  # The MCP tool surface is for `:mcp` keys only — an audit-export token
  # authenticates but has no tool business. Downstream, account Policy +
  # approval + the operator's runner scope decide what an agent key may do; the
  # key carries no per-key grant.
  defp require_mcp_key(conn) do
    if conn.assigns.api_key.kind == :mcp do
      :ok
    else
      {:error, -32002, "wrong key kind", %{required: "mcp"}}
    end
  end

  # `initialize` selects legacy semantics by definition (the modern revision
  # has no handshake), so it only ever negotiates a legacy revision — a client
  # requesting anything else is offered the latest legacy version, per the
  # legacy lifecycle's "respond with another supported version" rule.
  defp negotiated_protocol_version(%{"protocolVersion" => requested})
       when requested in @legacy_protocol_versions,
       do: requested

  defp negotiated_protocol_version(_params), do: @latest_legacy_protocol_version

  defp server_info, do: %{name: @server_name, version: AppVersion.version()}

  # The agent reads these at the start of every session, so a key in its last
  # week tells the agent to warn the user: rotation never extends a key, and
  # only a new key keeps this connection working.
  defp instructions(%{assigns: %{api_key: key, current_subject: subject}}) do
    case ApiKeys.expiry_warning(key, DateTime.utc_now()) do
      nil -> Instructions.text()
      warning -> Instructions.text() <> "\n\n" <> expiry_notice(warning, subject.account)
    end
  end

  defp expiry_notice(%{expires_at: expires_at, service_account: service_account}, account) do
    expires = Calendar.strftime(expires_at, "%-d %b %Y at %H:%M UTC")

    "This connection's Emisar API key expires on #{expires} and does not renew. " <>
      "After that, every Emisar call fails. Tell the user now: they need to create a new key " <>
      "at #{replacement_url(account, service_account)} and put it in this client's MCP " <>
      "configuration."
  end

  # A service account's replacement key must act as that service account, so it
  # is made on its own new-key page rather than as the user's personal key.
  defp replacement_url(account, nil),
    do: "#{EmisarWeb.Endpoint.url()}/app/#{account.slug}/agents"

  defp replacement_url(account, service_account) do
    "#{EmisarWeb.Endpoint.url()}/app/#{account.slug}/settings/service-accounts/" <>
      "#{service_account.id}/keys/new"
  end

  defp capabilities, do: %{tools: %{listChanged: false}}

  # A modern `server/discover` also advertises the 2026-07-28 extensions.
  # `initialize` and a legacy discover keep the legacy capability set: those
  # clients cannot call the modern-only extension methods.
  defp discover_capabilities(%{assigns: %{mcp_modern_request: true}}) do
    capabilities()
    |> Map.put(:resources, %{})
    |> Map.put(:extensions, %{
      TaskTools.extension() => %{},
      SkillTools.extension() => %{}
    })
  end

  defp discover_capabilities(_conn), do: capabilities()

  # `tools/list` and `server/discover` are CacheableResults on 2026-07-28. The
  # catalog is fixed per deploy, so an hour's client-side cache is safe;
  # "private" because the results ride authenticated, account-scoped requests
  # no shared intermediary may cache.
  defp put_catalog_cache_fields(%{assigns: %{mcp_modern_request: true}}, result),
    do: Map.merge(result, %{ttlMs: 3_600_000, cacheScope: "private"})

  defp put_catalog_cache_fields(_conn, result), do: result

  # The bridge persists a client-generated successor before proposing it on an
  # authenticated request. The portal installs those exact non-secret values
  # idempotently and acknowledges the digest; retrying on ordinary requests lets
  # a long-lived bridge cross into the rotation window without reconnecting.
  defp maybe_acknowledge_rotation(conn) do
    proposal = if bridge_client?(conn), do: rotation_proposal(conn), else: :error

    {prefix, hash} =
      case proposal do
        {:ok, prefix, hash} -> {prefix, hash}
        :error -> {nil, nil}
      end

    _ = ApiKeys.record_auto_rotation_support(prefix, hash, conn.assigns.current_subject)

    with {:ok, prefix, hash} <- proposal,
         {:ok, _successor} <-
           ApiKeys.install_auto_rotation_successor(
             prefix,
             hash,
             conn.assigns.current_subject
           ) do
      put_resp_header(conn, "x-emisar-rotation-ack", Base.encode16(hash, case: :lower))
    else
      _ -> conn
    end
  end

  defp rotation_proposal(conn) do
    case {
      get_req_header(conn, "x-emisar-rotation-prefix"),
      get_req_header(conn, "x-emisar-rotation-hash")
    } do
      {[prefix], [encoded_hash]} when byte_size(prefix) == 12 and byte_size(encoded_hash) == 64 ->
        with {:ok, hash} <- Base.decode16(encoded_hash, case: :mixed),
             true <- byte_size(hash) == 32 do
          {:ok, prefix, hash}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp bridge_client?(conn) do
    case get_req_header(conn, "user-agent") do
      [ua | _] -> String.starts_with?(ua, "emisar-mcp/")
      [] -> false
    end
  end

  # The stdio bridge stamps `emisar-mcp/<version>` in the User-Agent; extract
  # the version so the compatibility policy can judge it. A remote connector
  # (no bridge) has no such UA → nil → :unknown, which is never blocked.
  defp bridge_version(conn) do
    case get_req_header(conn, "user-agent") do
      ["emisar-mcp/" <> rest | _] ->
        rest |> String.split() |> List.first()

      _ ->
        nil
    end
  end

  # Refuse a below-minimum emisar-mcp bridge at both handshake surfaces —
  # `initialize` (legacy) and `server/discover` (2026-07-28) — when enforcement
  # is on: a structured JSON-RPC error naming the minimum + upgrade path, so
  # the operator's LLM surfaces a clear reason rather than a cryptic failure.
  # Warn-only mode (and :unknown/:outdated/:supported) hands back :ok.
  defp enforce_bridge_version(conn) do
    version = bridge_version(conn)

    if Compat.enforce_mcp?() and Compat.mcp_status(version) == :unsupported do
      {:error, -32003, "emisar-mcp bridge version unsupported",
       %{
         minimum: Compat.mcp_minimum(),
         your_version: version,
         upgrade: "Update the emisar-mcp bridge: https://emisar.dev/docs/connect-cli-agent"
       }}
    else
      :ok
    end
  end

  # clientInfo is client-supplied at `initialize`. Snapshot the known
  # string fields against the authenticated key so runs dispatched after
  # can name the client. Best-effort — never affects the handshake reply.
  defp capture_client_info(conn, params) do
    key = conn.assigns[:api_key]
    info = client_info_snapshot(conn, params)

    if not is_nil(key) and is_map(info), do: ApiKeys.record_client_info(key, info)
    :ok
  end

  # The connecting client's identity — its clientInfo, plus the emisar-mcp
  # bridge version from the UA (which the console warns on when stale). Only
  # recorded when clientInfo carries a name, so garbage never clobbers a good
  # prior value.
  defp client_info_snapshot(conn, params) do
    case sanitize_client_info(Map.get(params, "clientInfo")) do
      nil -> nil
      info -> put_bridge_version(info, ValidationError.safe_version(bridge_version(conn)))
    end
  end

  defp put_bridge_version(info, nil), do: info
  defp put_bridge_version(info, version), do: Map.put(info, "bridge_version", version)

  defp sanitize_client_info(%{} = info) do
    clean =
      %{
        "name" => clip_client_field(info["name"]),
        "version" => clip_client_field(info["version"]),
        "title" => clip_client_field(info["title"])
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    # Only record when there's an actual name, so empty/garbage clientInfo
    # never clobbers a good prior value.
    if Map.has_key?(clean, "name"), do: clean, else: nil
  end

  defp sanitize_client_info(_), do: nil

  defp clip_client_field(s) when is_binary(s) do
    # Strip control/format/surrogate characters — clientInfo is snapshotted onto
    # every run and rendered in the audit trail and console, where a bidi
    # override would deceive.
    cleaned = s |> Emisar.SafeText.strip() |> String.trim()

    case cleaned do
      "" -> nil
      value -> String.slice(value, 0, 200)
    end
  end

  defp clip_client_field(_), do: nil
end
