defmodule EmisarWeb.MCP.TaskTools do
  @moduledoc """
  The `io.modelcontextprotocol/tasks` extension over `run_action` operations.

  A 2026-07-28 client that declares the extension on a `tools/call` may get a
  task instead of a result when the dispatched runs are still unfinished. The
  task is the existing MCP operation: its operation id is the `taskId`, its
  runs decide the task status, and the completed result is the `run_action`
  result the call would have returned had it waited for every run to finish.
  Clients that do not declare the extension never see any of this.

  Approval stays in the console. While a run waits for one, a client that
  declares URL-mode elicitation gets one keyed input request per approval that
  links to its console page. Answering only acknowledges the link; the task
  then reports `working` until an authorized person decides in Emisar.
  """

  alias Emisar.{Approvals, MCPOperations, Runs}
  alias EmisarWeb.MCP.{ResponseBudget, Service, Transport}

  @extension "io.modelcontextprotocol/tasks"
  @poll_interval_ms 5_000
  @cancel_reason "cancelled by the MCP client"

  # Fixed, server-authored text. It never interpolates request data.
  @approval_message "This action waits for an authorized person to approve it in Emisar. " <>
                      "Open the approval page to review it, or share the link with an approver. " <>
                      "The decision is made in Emisar, not in this conversation."

  @doc "The extension identifier this module implements."
  def extension, do: @extension

  @doc """
  True when a successful `run_action` payload still has an unfinished run, so a
  task-capable client should poll a task instead of holding the call open.
  """
  def unfinished?(%{ok: true, runs: [_ | _] = runs}),
    do: Enum.any?(runs, &(not Runs.terminal_status?(String.to_existing_atom(&1.status))))

  def unfinished?(_payload), do: false

  @doc "Builds the `CreateTaskResult` for a dispatched `run_action` operation."
  def create(conn, operation_id, params) do
    case snapshot(conn, operation_id) do
      {:ok, operation, runs} ->
        task = task(conn, operation, runs, params, :summary)
        {:ok, Map.put(task, :resultType, "task")}

      :not_found ->
        :not_found
    end
  end

  @doc "Answers `tasks/get` with the task's current detail."
  def get(conn, params) do
    case snapshot(conn, params["taskId"]) do
      {:ok, operation, runs} -> {:ok, task(conn, operation, runs, params, :detail)}
      :not_found -> task_not_found()
    end
  end

  @doc """
  Answers `tasks/update`. Only responses to keys the task currently has
  outstanding are recorded; anything else is ignored, as the extension asks.
  """
  def update(conn, params) do
    case snapshot(conn, params["taskId"]) do
      {:ok, operation, runs} -> record_answers(conn, operation, runs, params)
      :not_found -> task_not_found()
    end
  end

  defp record_answers(conn, operation, runs, params) do
    responses = if is_map(params["inputResponses"]), do: params["inputResponses"], else: %{}

    {approvals, _message} = approval_wait(conn, runs)

    answered =
      approvals
      |> outstanding_approvals(operation)
      |> Enum.map(& &1.key)
      |> Enum.filter(&Map.has_key?(responses, &1))

    if answered != [] do
      subject = conn.assigns.current_subject
      # A sweep can prune the operation between the read and this write;
      # the acknowledgement is eventually consistent either way.
      _ = MCPOperations.record_answered_inputs(operation, answered, subject)
    end

    {:ok, %{}}
  end

  @doc """
  Answers `tasks/cancel`. Cancellation is cooperative: every run that has not
  reached a runner is cancelled the way `cancel_run` would; a run already
  delivered stays for an operator to stop from the console.
  """
  def cancel(conn, params) do
    case snapshot(conn, params["taskId"]) do
      {:ok, _operation, runs} -> cancel_runs(conn, runs)
      :not_found -> task_not_found()
    end
  end

  defp cancel_runs(conn, runs) do
    subject = conn.assigns.current_subject

    for run <- runs, not Runs.terminal_status?(run.status) do
      case Runs.cancel_mcp_run(run.id, subject, @cancel_reason) do
        {:ok, _run} -> :ok
        {:error, _not_cancellable} -> :ok
      end
    end

    {:ok, %{}}
  end

  # The task lookup is the operation recovery read: account and credential
  # lineage scoped, so another key's task id reads as unknown.
  defp snapshot(conn, task_id) when is_binary(task_id) do
    subject = conn.assigns.current_subject

    with {:ok, %MCPOperations.Operation{tool: :run_action} = operation} <-
           MCPOperations.fetch_recovery(task_id, subject),
         {:ok, [_ | _] = runs} <- Runs.list_runs_by_mcp_operation(operation.id, subject) do
      {:ok, operation, runs}
    else
      _ -> :not_found
    end
  end

  defp snapshot(_conn, _task_id), do: :not_found

  defp task_not_found, do: {:error, -32_602, "Failed to retrieve task: Task not found"}

  # `:summary` is the plain Task a CreateTaskResult carries; `:detail` adds the
  # status-specific payload `tasks/get` returns (`result`, `inputRequests`).
  defp task(conn, operation, runs, params, shape) do
    base = %{
      taskId: operation.operation_id,
      createdAt: operation.inserted_at,
      lastUpdatedAt: last_updated_at(operation, runs),
      ttlMs: MCPOperations.replay_window_s() * 1_000,
      pollIntervalMs: @poll_interval_ms
    }

    cond do
      Enum.all?(runs, &(&1.status == :cancelled)) ->
        Map.put(base, :status, "cancelled")

      Enum.all?(runs, &Runs.terminal_status?(&1.status)) and shape == :summary ->
        Map.put(base, :status, "completed")

      Enum.all?(runs, &Runs.terminal_status?(&1.status)) ->
        base
        |> Map.put(:status, "completed")
        |> Map.put(:result, completed_result(conn, operation, runs))

      true ->
        unfinished_task(conn, base, operation, runs, params, shape)
    end
  end

  # Every unfinished task names what it waits for in `statusMessage`, from the
  # first response on: the model reads this text, while an input request goes
  # to the user through the client and the model never sees it.
  defp unfinished_task(conn, base, operation, runs, params, shape) do
    {approvals, message} = approval_wait(conn, runs)
    outstanding = outstanding_approvals(approvals, operation)
    base = Map.put(base, :statusMessage, message)

    cond do
      outstanding == [] or not Transport.declares_url_elicitation?(params) ->
        Map.put(base, :status, "working")

      shape == :summary ->
        Map.put(base, :status, "input_required")

      true ->
        base
        |> Map.put(:status, "input_required")
        |> Map.put(:inputRequests, Map.new(outstanding, &approval_input_request/1))
    end
  end

  # The result `run_action` returns, rendered from the finished runs.
  defp completed_result(conn, operation, runs) do
    subject = conn.assigns.current_subject

    payload = %{
      ok: true,
      operation_id: operation.operation_id,
      action_id: operation.action_id,
      pack_ref: operation.pack_ref,
      runs: Service.fixed_run_summaries(runs, subject, tail_scope: Service.cursor_scope(conn))
    }

    ResponseBudget.fixed_result(payload, false)
  end

  defp outstanding_approvals(approvals, operation),
    do: Enum.reject(approvals, &(&1.key in operation.answered_input_keys))

  defp approval_wait(conn, runs) do
    case Enum.filter(runs, &(&1.status == :pending_approval)) do
      [] -> {[], "The action was dispatched and has not finished yet."}
      gated -> gated_approval_wait(gated, conn.assigns.current_subject)
    end
  end

  defp gated_approval_wait(runs, subject) do
    case Approvals.project_approval_states_for_visible_runs(runs, subject) do
      {:ok, states} ->
        links =
          for run <- runs,
              %{status: :pending} = state <- [Map.get(states, run.id)] do
            summary = Service.approval_summary(state, subject)

            %{
              key: "approval-" <> state.request_id,
              url: summary.url,
              expires_at: summary.expires_at
            }
          end

        {links, status_message(links, states)}

      {:error, _reason} ->
        {[], "The current approval status is unavailable."}
    end
  end

  defp approval_input_request(%{key: key, url: url}) do
    {key,
     %{
       method: "elicitation/create",
       params: %{mode: "url", message: @approval_message, url: url}
     }}
  end

  defp status_message([], states) do
    if Enum.any?(states, fn {_run_id, state} -> state.status == :expired end),
      do: "The approval deadline passed. Emisar is updating the run status.",
      else: "Emisar is updating the gated run status."
  end

  defp status_message(approvals, _states) do
    "Waiting for an authorized person to approve it in Emisar: " <>
      Enum.map_join(approvals, "; ", &approval_link/1) <> "."
  end

  defp approval_link(%{url: url, expires_at: %DateTime{} = expires_at}),
    do: "#{url} (expires #{Calendar.strftime(expires_at, "%Y-%m-%d %H:%M UTC")})"

  defp approval_link(%{url: url}), do: url

  defp last_updated_at(operation, runs) do
    Enum.reduce(runs, operation.inserted_at, fn run, latest ->
      if DateTime.compare(run.updated_at, latest) == :gt, do: run.updated_at, else: latest
    end)
  end
end
