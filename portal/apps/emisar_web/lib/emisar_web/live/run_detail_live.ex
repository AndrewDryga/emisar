defmodule EmisarWeb.RunDetailLive do
  use EmisarWeb, :live_view
  alias Emisar.{Approvals, Audit, Runbooks, Runners, Runs}
  alias EmisarWeb.Permissions
  alias EmisarWeb.RunStatuses

  # The output terminal shows the most-recent N chunks — the live stream caps at
  # it (stream_insert :limit) AND the initial mount load fetches exactly it — so
  # a >N-chunk run reads identically whether watched live or reloaded, instead of
  # live showing the newest N and a reload showing the oldest N. A note flags the
  # trim so partial output never reads as complete.
  @event_window 500
  defp event_window, do: @event_window

  defp output_pre_classes do
    "max-h-[60vh] overflow-auto whitespace-pre-wrap break-all bg-black/60 p-4 font-mono text-xs leading-normal text-zinc-300"
  end

  # The run row's count moves only on a status broadcast, never per chunk, so
  # the viewer also counts the chunks it received: the mount read plus every
  # chunk streamed since. A run with no output at mount still reads as trimmed
  # once its live output outgrows the window.
  defp events_truncated?(run, received_count),
    do: max(run.progress_event_count, received_count) > @event_window

  # "Load earlier output" is offered only for terminal runs: a running run's
  # stream evicts to the most-recent window, so paging earlier chunks in would
  # fight that eviction. A terminal run streams nothing more, so backfill is safe.
  defp can_load_earlier?(%{status: status}, more_earlier?),
    do: Runs.terminal_status?(status) and more_earlier?

  defp event_seq(nil), do: nil
  defp event_seq(%{seq: seq}), do: seq

  def mount(%{"id" => id}, _session, socket) do
    subject = socket.assigns.current_subject

    case Runs.fetch_run_by_id(id, subject, preload: [:runner, :attribution]) do
      # A denied role and a missing run are indistinguishable — never leak
      # existence, never crash on {:error, :unauthorized}.
      {:error, _} ->
        {:ok,
         socket
         |> put_flash(:error, "Run not found.")
         |> push_navigate(to: ~p"/app/#{socket.assigns.current_account}/runs")}

      {:ok, run} ->
        if connected?(socket) do
          Runs.subscribe_run(run.account_id, run.id)
        end

        # Load the SAME window the live stream converges to — the most-recent
        # @event_window chunks, chronological — so a >window run reads identically
        # live or reloaded. Deferred behind connected?/1 so the dead render doesn't
        # run the heavy read a second time (same pattern as run_new_live).
        #
        # Three states, never conflated: the dead render hasn't read yet
        # (:loading), a transient read failure must not raise inside mount and
        # must not claim the run produced nothing (:error), and :loaded is the
        # only state in which an empty window means "no output captured".
        {events, output_state} =
          if connected?(socket) do
            case Runs.list_recent_events_for_run(run, event_window(), subject) do
              {:ok, evts} -> {evts, :loaded}
              {:error, _} -> {[], :error}
            end
          else
            {[], :loading}
          end

        # The review and its audit refs are deferred together. A half-loaded
        # pair once left the dead render holding a real decision and no decider,
        # so the static HTML of EVERY approved run named "a former member" on the
        # page an auditor opens to answer exactly that question. Omitting the row
        # until the socket connects states nothing instead of something false.
        {review, approval_events} =
          if connected?(socket), do: load_review(subject, run), else: {nil, nil}

        # A vote below quorum changes the request, not the run, so the ledger
        # follows the request's own feed — the one the approval page repaints from.
        if review && connected?(socket) do
          Approvals.subscribe_request(run.account_id, review.request_id)
        end

        execution_runbook = if connected?(socket), do: execution_runbook(run, subject)

        {:ok,
         socket
         |> assign(:page_title, "Run #{run.action_id}")
         |> assign(:run, run)
         |> refresh_action_access()
         |> assign(:action_args, visible_action_args(run, subject))
         |> assign(:review, review)
         |> assign(:approval_events, approval_events)
         |> assign(:execution_runbook, execution_runbook)
         |> assign(:runner_connection, runner_connection(run))
         # Whether any output was persisted — gates the output panel for an
         # errored run so "result never arrived" doesn't render an empty terminal.
         |> assign(:output_present?, events != [])
         |> assign(:output_state, output_state)
         |> assign(:oldest_seq, event_seq(List.first(events)))
         |> assign(:received_count, length(events))
         |> assign(:more_earlier?, events_truncated?(run, length(events)))
         |> stream(:events, events)}
    end
  end

  # The review a gated run stood through, from the SAME projection the agent
  # reads on `wait_for_run`, so the two surfaces cannot disagree. Its gate is
  # the run's: view_runs and the caller's own account (the votes-permission
  # decision — anyone who can view a run can see its review); the approvals
  # permission belongs to deciding, not to reading what was decided. A run
  # policy never gated has no review, and a refused or failed read renders no
  # row rather than an empty ledger presented as "nobody voted".
  defp load_review(subject, run) do
    review =
      case Approvals.project_reviews_for_visible_runs([run], subject) do
        {:ok, reviews} -> Map.get(reviews, run.id)
        {:error, _reason} -> nil
      end

    {review, approval_event_refs(review, subject)}
  end

  # A runbook step's parent, named in "Dispatched by". The execution and its runbook
  # are read through the Runbooks context, so its own view gate decides whether
  # the link renders. A deleted runbook still names its execution, as the
  # execution page itself does; anything unreadable renders no fact.
  defp execution_runbook(%Runs.ActionRun{runbook_execution_id: nil}, _subject), do: nil

  defp execution_runbook(%Runs.ActionRun{runbook_execution_id: execution_id}, subject) do
    with {:ok, execution} <- Runbooks.fetch_execution_by_id(execution_id, subject),
         {:ok, runbook} <- Runbooks.fetch_runbook_for_execution(execution, subject) do
      runbook
    else
      _ -> nil
    end
  end

  # The audit page's own gate decides whether the record link renders: a member
  # who cannot read the audit log still reads the review, just without it.
  defp approval_event_refs(%{request_id: id}, subject) do
    case Audit.approval_event_refs([id], subject) do
      {:ok, %{^id => refs}} -> refs
      _ -> nil
    end
  end

  defp approval_event_refs(nil, _subject), do: nil

  # A bare single-approver hold with nothing recorded yet is told by the
  # "Waiting for approval" block above; the row earns its place once there is a
  # decision, a vote, an override, or a quorum to count toward.
  defp show_review?(nil), do: false
  defp show_review?(%{decisions: [_ | _]}), do: true
  defp show_review?(%{override: %{}}), do: true
  defp show_review?(%{status: status}) when status in [:approved, :denied, :expired], do: true
  defp show_review?(%{required_approvals: required}), do: required > 1

  defp review_verdict(:pending), do: "Pending"
  defp review_verdict(:approved), do: "Approved"
  defp review_verdict(:denied), do: "Denied"
  defp review_verdict(:expired), do: "Expired"
  defp review_verdict(:cancelled), do: "Cancelled"

  # The ledger in decision order; an override closes it as its own receipt and
  # is never counted as a vote — the projection keeps the two apart, so the
  # page only lays them end to end.
  defp review_entries(%{decisions: votes, override: nil}), do: votes

  defp review_entries(%{decisions: votes, override: override}),
    do: votes ++ [Map.put(override, :decision, :override)]

  # The name is the membership's fact: a reviewer this account no longer knows
  # keeps their vote but not a name (the approvals surfaces say the same).
  defp reviewer_label(nil), do: "Former member"
  defp reviewer_label(name), do: name

  defp decision_icon(:approve), do: "action.approve"
  defp decision_icon(:deny), do: "action.deny"
  defp decision_icon(:override), do: "state.warning"

  defp decision_icon_class(:approve), do: "text-brand-400"
  defp decision_icon_class(:deny), do: "text-rose-400"
  defp decision_icon_class(:override), do: "text-amber-400"

  defp decision_verb(%{decision: :approve}), do: "approved"
  defp decision_verb(%{decision: :deny}), do: "denied"

  defp decision_verb(%{decision: :override, waived_approvals: waived}),
    do: "overrode the review requirement · #{plural(waived, "approval")} waived"

  defp omitted_label(count), do: "#{plural(count, "earlier decision")} not shown"

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(count, noun), do: "#{count} #{noun}s"

  def handle_info({:run_updated, run}, socket) do
    old = socket.assigns.run
    run = keep_dispatch_associations(run, old)

    # If status flips to/from pending_approval, refresh the review so the
    # banner and the ledger update without a page reload.
    {:noreply,
     socket
     |> assign(:run, run)
     |> reload_settled_output(old)
     |> refresh_action_access()
     |> assign(:action_args, visible_action_args(run, socket.assigns.current_subject))
     |> assign_review(run)}
  end

  def handle_info({:approval_request_updated, _request}, socket) do
    {:noreply, assign_review(socket, socket.assigns.run)}
  end

  # A live-appending stream never evicts on its own, so a chatty run streaming
  # thousands of progress chunks would grow the viewer's DOM without bound. Cap
  # the client at the most-recent 500 events — stream/4's :limit does not carry
  # to stream_insert/4, so it must be passed on every insert. Server socket
  # memory is unaffected (streams are write-only to the client).
  def handle_info({:run_event, event}, socket) do
    {:noreply,
     socket
     |> stream_insert(:events, event, limit: -@event_window)
     |> assign(:output_present?, true)
     |> update(:received_count, &(&1 + 1))}
  end

  def handle_info(%{event: "presence_diff"} = event, socket) do
    connection =
      Runners.project_connection(
        socket.assigns.runner_connection,
        socket.assigns.run.runner_id,
        Runners.normalize_connection_change(event)
      )

    {:noreply, assign(socket, :runner_connection, connection)}
  end

  def handle_info(
        {:list_changed, :team, "membership.runner_access_changed", membership_id},
        %{assigns: %{current_subject: %{membership_id: membership_id}}} = socket
      ) do
    {:noreply, refresh_action_access(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  # A broadcast and a cancellation both hand back the run's bare row; keep the
  # associations loaded at mount (:runner, :api_key, :initiating_membership) so
  # the runner label and "Dispatched by" don't degrade to "a removed runner" and
  # "—"/"LLM agent". The run's own columns (status, policy, timing, progress
  # counts) come from the fresh struct; only the dispatch-time associations carry.
  defp keep_dispatch_associations(%Runs.ActionRun{} = run, %Runs.ActionRun{} = old) do
    %{
      run
      | runner: old.runner,
        api_key: old.api_key,
        initiating_membership: old.initiating_membership
    }
  end

  # The live stream keeps only the newest @event_window chunks on the client, so
  # a run that outgrew the window has shed chunks the mount-time paging anchor
  # never saw. When the run settles, re-read the window the way mount does, so
  # "Load earlier output" pages back from what the viewer actually holds. Only
  # the move into a terminal status reads; later updates keep loaded pages.
  defp reload_settled_output(%{assigns: %{run: run}} = socket, %Runs.ActionRun{} = old) do
    if Runs.terminal_status?(run.status) and not Runs.terminal_status?(old.status) and
         events_truncated?(run, socket.assigns.received_count) do
      case Runs.list_recent_events_for_run(run, event_window(), socket.assigns.current_subject) do
        {:ok, events} ->
          socket
          |> assign(:output_present?, socket.assigns.output_present? or events != [])
          |> assign(:output_state, :loaded)
          |> assign(:oldest_seq, event_seq(List.first(events)))
          |> assign(:more_earlier?, true)
          |> stream(:events, events, reset: true)

        # The viewer keeps what it streamed; the failure callout asks for the
        # reload that rebuilds the window, instead of passing it off as complete.
        {:error, _reason} ->
          assign(socket, :output_state, :error)
      end
    else
      socket
    end
  end

  defp assign_review(socket, run) do
    {review, approval_events} = load_review(socket.assigns.current_subject, run)

    socket
    |> assign(:review, review)
    |> assign(:approval_events, approval_events)
  end

  defp refresh_action_access(socket) do
    can_cancel? =
      connected?(socket) and not Runs.terminal_status?(socket.assigns.run.status) and
        Runs.cancellation_allowed?([socket.assigns.run], socket.assigns.current_subject)

    assign(socket, :can_cancel?, can_cancel?)
  end

  # Runs owns the decode + sensitivity replacement; an unauthorized or
  # undecodable projection renders no Arguments panel at all.
  defp visible_action_args(run, subject) do
    case Runs.project_action_args(run, subject) do
      {:ok, args} -> args
      {:error, _reason} -> %{}
    end
  end

  def handle_event("cancel", _params, socket) do
    Permissions.gated(
      socket,
      Runs.subject_can_cancel_run?(socket.assigns.current_subject),
      fn socket ->
        case Runs.cancel_run(
               socket.assigns.run,
               socket.assigns.current_subject,
               "operator cancelled"
             ) do
          {:ok, run} ->
            message =
              case run.status do
                :cancelled -> "Run cancelled."
                :cancelling -> "Cancellation requested. Waiting for the runner to stop."
                _ -> "This run has already finished."
              end

            old = socket.assigns.run
            run = keep_dispatch_associations(run, old)

            # A cancel that finds the run already finished settles it here, ahead
            # of the run's own broadcast.
            {:noreply,
             socket
             |> assign(:run, run)
             |> reload_settled_output(old)
             |> put_flash(:info, message)}

          _ ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "Couldn't cancel the run. Refresh the page to check its status."
             )}
        end
      end
    )
  end

  # Page the next-older window of trimmed output into a terminal run's viewer.
  # The subject-gated read is the authorization gate; a vanished run or the start
  # of output is a quiet no-op rather than a crash.
  def handle_event("load_earlier", _params, socket) do
    %{run: run, oldest_seq: oldest_seq, current_subject: subject} = socket.assigns

    with true <- can_load_earlier?(run, socket.assigns.more_earlier?) and is_integer(oldest_seq),
         {:ok, page} <-
           Runs.list_events_for_run_before(run.id, oldest_seq, event_window() + 1, subject) do
      # Reading one row past the window is what tells us anything older remains,
      # so an exactly-full final page doesn't leave the control offering a no-op.
      {earlier, more_earlier?} =
        if length(page) > event_window(), do: {tl(page), true}, else: {page, false}

      socket =
        earlier
        |> Enum.reverse()
        |> Enum.reduce(socket, &stream_insert(&2, :events, &1, at: 0))
        |> assign(:oldest_seq, event_seq(List.first(earlier)) || oldest_seq)
        |> assign(:more_earlier?, more_earlier?)

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  # Both views are already present as escaped text. These commands only switch
  # the local presentation and its matching Copy target, so reviewing or copying
  # JSON never needs a LiveView round trip or a second authorization/data path.
  defp show_raw_output do
    JS.hide(to: "#run-output-json-view")
    |> JS.hide(to: "#run-output-copy-json")
    |> JS.show(to: "#run-output-raw-view")
    |> JS.show(to: "#run-output-raw-legend", display: "inline")
    |> JS.show(to: "#run-output-raw-tools", display: "flex")
    |> JS.show(to: "#run-output-copy-raw", display: "inline-flex")
    |> JS.set_attribute({"aria-pressed", "true"}, to: "#run-output-raw-toggle")
    |> JS.set_attribute({"aria-pressed", "false"}, to: "#run-output-json-toggle")
  end

  defp show_json_output do
    JS.hide(to: "#run-output-raw-view")
    |> JS.hide(to: "#run-output-raw-legend")
    |> JS.hide(to: "#run-output-raw-tools")
    |> JS.hide(to: "#run-output-copy-raw")
    |> JS.show(to: "#run-output-json-view")
    |> JS.show(to: "#run-output-copy-json", display: "inline-flex")
    |> JS.set_attribute({"aria-pressed", "false"}, to: "#run-output-raw-toggle")
    |> JS.set_attribute({"aria-pressed", "true"}, to: "#run-output-json-toggle")
  end

  def render(assigns) do
    ~H"""
    <.console_shell
      chrome={@shell_chrome}
      current_membership={@current_membership}
      current_subject={@current_subject}
      current_account={@current_account}
      section={:runs}
      width={:table}
    >
      <:title>
        <%!-- On a phone the long mono action id already fills the header, so the
             secondary runner line hides below sm — the Runner fact in the grid
             below still names it. --%>
        <.detail_header
          back="Runs"
          navigate={~p"/app/#{@current_account}/runs"}
          title={@run.action_id}
          mono
        >
          <:meta :if={@run.runner}>
            <span class="hidden sm:inline">on {runner_label(@run.runner)}</span>
          </:meta>
        </.detail_header>
      </:title>
      <:actions>
        <%!-- The run id, copyable for a ticket or a log grep — the full UUID
             without cluttering the meta strip (which deliberately dropped it). --%>
        <%!-- A design-system BUTTON like its row neighbors — the copy behavior
             is just the delegated data-copy attributes copy.js listens for,
             so it needs none of the code-panel copy chip's one-off styling. --%>
        <.button
          variant={:secondary}
          size={:md}
          data-copy-text={@run.id}
          data-copy-label-copied="Copied ID"
        >
          <.icon name="action.copy" class="-ml-0.5 h-3.5 w-3.5" />
          <span class="sm:hidden">Copy</span>
          <span class="hidden sm:inline">Copy ID</span>
        </.button>
        <%!-- Close the loop: the dispatch's slice of the audit trail. request_id
             groups the run's transitions, its grant use, and its cancel request
             (run events target the RUNNER, so a target filter would miss them).
             Subject-scoped by the audit page itself, so the link just
             pre-filters — it can't widen access. --%>
        <%!-- A BUTTON like its neighbors — a bare text link sandwiched between
             the Copy-id and Cancel buttons read as a third grammar in one row. --%>
        <.button
          navigate={~p"/app/#{@current_account}/audit?#{run_trail_query(@run)}"}
          variant={:secondary}
          size={:md}
        >
          <span class="sm:hidden">Audit trail</span>
          <span class="hidden sm:inline">View audit trail</span>
        </.button>
        <.confirm_button
          :if={
            @run.status in [:sent, :running, :pending, :pending_approval] and
              Runs.subject_can_cancel_run?(@current_subject)
          }
          id="cancel-run"
          disabled={not @can_cancel?}
          title="Cancel this run?"
          confirm_label="Cancel run"
          on_confirm={JS.push("cancel")}
        >
          <:body>
            <%= cond do %>
              <% @run.status == :pending_approval -> %>
                Cancel this run and its approval request. The action won't run.
              <% @run.status == :pending -> %>
                Remove this run from the queue. The action won't run.
              <% true -> %>
                Ask the runner to stop this action. Changes already made won't be undone.
            <% end %>
          </:body>
          Cancel run
        </.confirm_button>
        <p
          :if={
            connected?(@socket) and
              @run.status in [:sent, :running, :pending, :pending_approval] and
              Runs.subject_can_cancel_run?(@current_subject) and not @can_cancel?
          }
          class="text-sm text-zinc-400"
        >
          To cancel, you need action access to this run's runner and pack.
        </p>
      </:actions>

      <%!-- The page owns its rhythm (design-system §3.3): ONE space-y-12 child
           neutralizes the shell's space-y-6 and sets 48px between the major
           blocks (mt-4 = breathing room under the title); the attention stack
           keeps its own tight inner rhythm. --%>
      <div class="mt-4 space-y-12">
        <%!-- The STATUS block: the naked meta row plus, when the run is held /
             dead / blocked, its attention stack — grouped tight (mt-8) because
             the event blocks ELABORATE the status badge two lines up; floated
             as their own 48px section they read weaker than the section
             headers below while carrying the page's live state. --%>
        <div>
          <%!-- Run facts on the CANVAS — the naked meta row (the runner-detail
               grammar), no island. Status leads; ONE row at sm+ (natural widths
               fit the 7xl column); phones keep the tidy 2-col grid, the forensic
               timestamp spanning both columns via `wrap`. --%>
          <div class="grid grid-cols-2 gap-x-10 gap-y-8 sm:flex sm:flex-wrap sm:items-start sm:gap-x-14">
            <%!-- wrap: the status meaning rides a <.tooltip>, and scalar truncation
             is `overflow: hidden` — it would clip the bubble away entirely. --%>
            <.meta_field label="Status" wrap>
              <.tooltip text={RunStatuses.meaning(@run.status)} align={:left}>
                <.status_badge status={@run.status} />
              </.tooltip>
            </.meta_field>
            <.meta_field label="Runner">
              <.link
                :if={@run.runner}
                navigate={~p"/app/#{@current_account}/runners/#{@run.runner_id}"}
                class="truncate text-zinc-200 hover:text-brand-300"
              >
                {runner_label(@run.runner)}
              </.link>
              <.removed_runner
                :if={is_nil(@run.runner)}
                runner_id={@run.runner_id}
                class="text-zinc-400"
              />
            </.meta_field>
            <.meta_field label="Dispatched by" wrap>
              <% {who, via} = Runs.run_who_via(@run) %>
              <span class="block">
                <span :if={who} class="text-zinc-200">{who}</span>
                <%!-- A runbook step names its runbook in place of the bare
                     "runbook" channel, linked to the execution where its sibling
                     steps and any execution-wide approval are told together. --%>
                <span :if={via} class={if who, do: "text-zinc-400", else: "text-zinc-200"}>
                  <%= if @execution_runbook do %>
                    {if who, do: "via "}<.link
                      navigate={
                        ~p"/app/#{@current_account}/runbooks/#{@execution_runbook.id}/runs/#{@run.runbook_execution_id}"
                      }
                      class="text-zinc-200 hover:text-brand-300"
                    >{@execution_runbook.title}</.link>
                  <% else %>
                    {if who, do: "via #{via}", else: via}
                  <% end %>
                </span>
                <span :if={!who && !via} class="text-zinc-500">—</span>
                <span :if={version = Runs.client_version(@run)} class="text-zinc-400">
                  {version}
                </span>
              </span>
            </.meta_field>
            <%!-- Empty Duration / Exit code render the same muted em-dash placeholder
               (text-zinc-500) — never the value span's brighter/monospace styling,
               or the two "no value" cells look mismatched. --%>
            <.meta_field label="Duration">
              <span :if={@run.duration_ms} class="text-zinc-200">
                {format_duration(@run.duration_ms)}
              </span>
              <span :if={is_nil(@run.duration_ms)} class="text-zinc-500">—</span>
            </.meta_field>
            <%!-- The code is a fact the operator READS, so it stays neutral like
                 every peer value in this row (§7.42). STATUS above owns the
                 verdict; tinting 0 brand and 1 rose told it a second time, in a
                 second vocabulary, right beside the badge that already said it. --%>
            <.meta_field label="Exit code">
              <span :if={is_integer(@run.exit_code)} class="font-mono text-zinc-200">
                {@run.exit_code}
              </span>
              <span :if={is_nil(@run.exit_code)} class="text-zinc-500">—</span>
            </.meta_field>
            <%!-- Forensic (2026-06-30 21:39:54) to match the approval detail's WHEN —
               sibling detail pages describing the same event in two datetime
               dialects read as two authors. --%>
            <.meta_field label="Created" wrap>
              <.local_time
                value={@run.inserted_at}
                mode={:forensic}
                class="tabular-nums text-zinc-200"
              />
            </.meta_field>
          </div>

          <%!-- The ATTENTION stack — the run's held/failed/offline moment as
               EVENT BLOCKS (the icon-capped-spine grammar, §8.1), not wash
               boxes: amber = pending on someone/something, rose = a dead
               outcome. --%>
          <div :if={attention?(@run, @review, @runner_connection)} class="mt-8 space-y-8">
            <%!-- Approval hold — the run is waiting on a human decision. --%>
            <.event_block
              :if={@run.status == :pending_approval and @review}
              icon="state.awaiting_human"
              title="Waiting for approval"
            >
              <:body>Policy requires manual approval before this action can run.</:body>
              <div class="mt-4">
                <.button
                  tone={:amber}
                  size={:md}
                  class="group"
                  navigate={~p"/app/#{@current_account}/approvals/#{@review.request_id}"}
                >
                  View approval <.cta_arrow />
                </.button>
              </div>
            </.event_block>

            <%!-- Cancelled-with-reason — an approver's denial cancels the run and
               writes "approval denied: …" into reason_text; a bare grey badge
               would drop that reason. Driven by the run (not the approval row,
               which a prune may have removed). --%>
            <.event_block
              :if={@run.status == :cancelled and @run.reason_text not in [nil, ""]}
              id="run-cancelled"
              icon="state.cancelled"
              tone={:amber}
              title="Cancelled"
            >
              <:body>
                <span class="whitespace-pre-wrap">{cancellation_reason(@run.reason_text)}</span>
              </:body>
              <div :if={@review} class="mt-4">
                <.button
                  variant={:secondary}
                  tone={:amber}
                  size={:md}
                  class="group"
                  navigate={~p"/app/#{@current_account}/approvals/#{@review.request_id}"}
                >
                  View approval <.cta_arrow />
                </.button>
              </div>
            </.event_block>

            <.event_block
              :if={@run.status == :cancelling}
              icon="action.cancel"
              tone={:amber}
              title="Cancellation requested"
            >
              <:body>
                Waiting for the runner to confirm whether the action stopped.
              </:body>
            </.event_block>

            <%!-- Terminal cause — only when we got a message back. Titled and
               toned by the status so a failed command never reads as a system
               "Error". --%>
            <.event_block
              :if={@run.error_message}
              id="run-failure-cause"
              icon="state.warning"
              tone={:rose}
              title={RunStatuses.label(@run.status)}
            >
              <:body><span class="whitespace-pre-wrap">{@run.error_message}</span></:body>
            </.event_block>

            <.event_block
              :if={@run.local_audit_failed}
              icon="state.not_dispatched"
              tone={:rose}
              title="Runner audit record incomplete"
            >
              <:body>
                The runner couldn't save the final result to its local audit journal.
                The result and audit trail are available in emisar. Check the runner's audit storage.
              </:body>
            </.event_block>

            <%!-- Runner-dropped warning — in flight but its runner's socket is
               gone. Don't fake a terminal status; flag that output may be
               incomplete until it reconnects (or the timeout sweep errors it). --%>
            <.event_block
              :if={@run.status in [:sent, :running, :cancelling] and @runner_connection == :offline}
              icon="state.not_dispatched"
              title="Runner offline"
            >
              <:body>
                The runner lost its connection, so output may be incomplete. The action may still be running.
                <.doc_link href={~p"/docs/runner-fleet#offline"}>Troubleshoot the connection</.doc_link>
              </:body>
            </.event_block>

            <%!-- Queued but its target runner is offline — nothing's running yet,
               so say what's actually blocking it. --%>
            <.event_block
              :if={@run.status == :pending and @runner_connection == :offline}
              icon="state.not_dispatched"
              title="Queued: runner offline"
            >
              <:body>
                This run is waiting for {runner_label(@run.runner)} to reconnect.
                If the wait is longer than the dispatch timeout, the run ends with an error.
                <.doc_link href={~p"/docs/runner-fleet#offline"}>Troubleshoot the connection</.doc_link>
              </:body>
            </.event_block>
          </div>
        </div>

        <%!-- ONE why-cluster on the canvas — who asked and what policy said,
             together (the decision-record grammar), not a boxed card. The
             verdict is told ONCE by the status badge above; this carries the
             WHY plus the matched-rules/version audit trail. Policy hidden for
             `allow` (the boring default the run wouldn't exist without). --%>
        <section :if={
          @run.reason not in [nil, ""] or @run.evidence not in [nil, ""] or
            @run.expected not in [nil, ""] or show_policy?(@run) or show_review?(@review)
        }>
          <.section_header title="Request details" />
          <dl class="space-y-5">
            <div :if={@run.reason && @run.reason != ""}>
              <dt
                :if={not lone_reason?(@run)}
                class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400"
              >
                Reason
              </dt>
              <dd class={[
                "text-sm leading-relaxed text-zinc-200",
                not lone_reason?(@run) && "mt-1"
              ]}>
                <span class="whitespace-pre-wrap">{@run.reason}</span>
              </dd>
            </div>
            <%!-- The optional justification chain the agent gave alongside the
                 reason — what it observed, then the outcome it expected. Rendered
                 only when populated (operator runs carry neither). --%>
            <div :if={@run.evidence && @run.evidence != ""}>
              <dt class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
                Evidence
              </dt>
              <dd class="mt-1 text-sm leading-relaxed text-zinc-200">
                <span class="whitespace-pre-wrap">{@run.evidence}</span>
              </dd>
            </div>
            <div :if={@run.expected && @run.expected != ""}>
              <dt class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
                Expected outcome
              </dt>
              <dd class="mt-1 text-sm leading-relaxed text-zinc-200">
                <span class="whitespace-pre-wrap">{@run.expected}</span>
              </dd>
            </div>
            <div :if={show_policy?(@run)}>
              <%!-- Plain field-key like REASON above — one icon on one label
                   made the pair read as two different kinds of fact. --%>
              <dt class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
                Policy
              </dt>
              <%!-- The version rides the policy line itself — a lone "Policy v1"
                   row below read as a second, unexplained fact. --%>
              <dd
                :if={@run.policy_reason && @run.policy_reason != ""}
                class="mt-1 text-sm leading-relaxed text-zinc-200"
              >
                {@run.policy_reason}
                <span :if={is_integer(@run.policy_version)} class="text-xs text-zinc-400">·
                v{@run.policy_version}</span>
              </dd>
              <dd
                :if={matched_rules_label(@run.matched_rules) != "—"}
                class="mt-1.5 text-xs text-zinc-400"
              >
                Matched rules
                <span class="font-mono text-zinc-400">
                  {matched_rules_label(@run.matched_rules)}
                </span>
              </dd>
            </div>
            <%!-- The human review this run stood through — the record's answer
                 to "who let this run" (or refused it). The verdict and its
                 tally are told once; the ledger below is the approval detail's
                 own vote grammar: who, what, when, and the note they logged, an
                 owner's override closing it as its own receipt, never a vote. --%>
            <div :if={show_review?(@review)} id="run-approval" data-shot="run-approval">
              <dt class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
                Approval
              </dt>
              <dd class="mt-1 text-sm leading-relaxed text-zinc-200">
                {review_verdict(@review.status)}
                <span :if={@review.required_approvals > 1} class="text-zinc-400">
                  · {@review.approved_count} of {@review.required_approvals} approvals
                </span>
              </dd>
              <dd :if={review_entries(@review) != []} class="mt-1">
                <ul class="divide-y divide-zinc-800/70">
                  <li
                    :for={entry <- review_entries(@review)}
                    class="flex items-start gap-3 py-3 text-sm"
                  >
                    <.icon
                      name={decision_icon(entry.decision)}
                      class={"mt-0.5 h-4 w-4 flex-none " <> decision_icon_class(entry.decision)}
                    />
                    <div class="min-w-0 flex-1">
                      <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                        <span class="min-w-0 flex-1 truncate text-zinc-200">
                          {reviewer_label(entry.actor)}
                        </span>
                        <span class="text-xs text-zinc-400">{decision_verb(entry)}</span>
                        <.local_time
                          value={entry.decided_at}
                          mode={:forensic}
                          class="text-xs tabular-nums text-zinc-400"
                        />
                      </div>
                      <%!-- The note arrives bounded in encoded bytes: the receipt
                           is one projection for this page and the MCP frame, and
                           that frame is budgeted in bytes. So the cut is drawn
                           here like the bounded command line's, because quotes
                           around a clipped note publish it as the whole one. --%>
                      <p :if={entry.reason} class="mt-1.5 text-sm leading-relaxed text-zinc-300">
                        “{entry.reason}<span :if={entry.reason_truncated} class="text-zinc-500">…</span>”
                      </p>
                    </div>
                  </li>
                </ul>
              </dd>
              <dd :if={@review.decisions_omitted > 0} class="text-xs text-zinc-400">
                {omitted_label(@review.decisions_omitted)}
              </dd>
              <dd :if={@approval_events && @approval_events.final} class="mt-2">
                <.link
                  navigate={~p"/app/#{@current_account}/audit/#{@approval_events.final}"}
                  class="group inline-flex min-h-10 items-center gap-1 text-xs font-medium text-brand-400 hover:text-brand-300"
                >
                  View audit record <.cta_arrow />
                </.link>
              </dd>
            </div>
          </dl>
        </section>

        <%!-- Self-reported MCP client metadata (correlation with the operator's
             own MDM/EDR/inventory) — labeled as self-reported, never verified
             posture. Renders nothing for non-MCP runs. --%>
        <.mcp_client_metadata metadata={@run.mcp_client_metadata} />

        <%!-- Arguments before output. Operators read the page top→down:
             "what was called → what came back" — all input context above the
             result. The code panels ARE the earned artifact boxes. --%>
        <.code_panel
          :if={@action_args != %{}}
          label="Arguments"
          annotation={@run.args_sha256 && "sha256:#{@run.args_sha256}"}
          max_h="max-h-64"
          code={format_json(@action_args)}
        />

        <%!-- The exact shell command the runner ran. Sensitive arg values are
             redacted runner-side — the audit-grade record of what executed. --%>
        <.code_panel
          :if={@run.executed_command && @run.executed_command != ""}
          label="Executed command"
          annotation={
            if @run.executed_command_truncated,
              do: "Truncated · redacted",
              else: "Redacted"
          }
          code={@run.executed_command}
        />

        <%!-- Output stream — the main event, in the code_panel ARTIFACT frame
             (island fill + solid zinc-800 edge + 16px title) but hand-rolled:
             it streams chunk spans into the <pre>, which code_panel's static
             `code` attr can't (the one sanctioned hand-roll, design-console-ux §1).
             Hidden for statuses where the panel would just be blank. --%>
        <%!-- credo:disable-for-next-line Emisar.Checks.NoIslandContainers — earned: the run terminal frame (the sanctioned hand-rolled code_panel) --%>
        <div
          :if={show_output?(@run, @output_present?, @output_state)}
          data-shot="run-output"
          class="overflow-hidden rounded-xl bg-zinc-900/60 shadow-[inset_0_1px_0_0_rgba(255,255,255,0.05)] ring-1 ring-zinc-800"
        >
          <header class="flex flex-wrap items-center justify-between gap-3 border-b border-zinc-800/70 px-4 py-2">
            <div class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1">
              <h3 class="font-display text-base font-semibold tracking-[-0.012em] text-zinc-100">
                Output
              </h3>
              <%!-- Streaming affordance — a pulsing pill while the run is still
                   in flight, so an idle terminal reads as "more is coming",
                   not "this is the final output". Gone once terminal. --%>
              <span
                :if={@run.status in [:sent, :running, :cancelling]}
                class="inline-flex items-center gap-1 rounded-full bg-brand-500/10 px-2 py-0.5 text-[10px] font-medium text-brand-300 ring-1 ring-brand-500/30"
              >
                <span class="h-1.5 w-1.5 animate-pulse rounded-full bg-brand-400"></span> Streaming…
              </span>
              <span
                :if={@output_present?}
                id="run-output-raw-legend"
                class="font-mono text-[11px] text-zinc-400"
              >stderr highlighted</span>
            </div>
            <div class="ml-auto flex flex-wrap items-center justify-end gap-2">
              <div
                :if={
                  (@run.status in [:sent, :running, :cancelling] and
                     events_truncated?(@run, @received_count)) or
                    can_load_earlier?(@run, @more_earlier?)
                }
                id="run-output-raw-tools"
                class="flex items-center gap-3 font-mono text-[11px] text-zinc-400"
              >
                <%!-- Trimmed head: a running run can only show the live window, so it
                     says so; a terminal run offers to page the earlier output back
                     in (gated so backfill never fights the live stream's eviction). --%>
                <span
                  :if={
                    @run.status in [:sent, :running, :cancelling] and
                      events_truncated?(@run, @received_count)
                  }
                  class="text-amber-400/80"
                >
                  Showing recent output · earlier output hidden
                </span>
                <.button
                  :if={can_load_earlier?(@run, @more_earlier?)}
                  variant={:secondary}
                  size={:sm}
                  phx-click="load_earlier"
                >
                  Load earlier output
                </.button>
              </div>
              <div class="flex shrink-0 items-center gap-2">
                <.segmented_filter_group
                  :if={is_map(@run.structured_output)}
                  label="Output view"
                >
                  <.segmented_filter
                    id="run-output-raw-toggle"
                    active?={true}
                    aria-controls="run-output-raw-view"
                    phx-click={show_raw_output()}
                  >
                    Text
                  </.segmented_filter>
                  <.segmented_filter
                    id="run-output-json-toggle"
                    active?={false}
                    aria-controls="run-output-json-view"
                    phx-click={show_json_output()}
                  >
                    JSON
                  </.segmented_filter>
                </.segmented_filter_group>
                <.copy_button
                  :if={@output_present?}
                  id="run-output-copy-raw"
                  target="#run-output"
                  aria-live="polite"
                  class="shrink-0 bg-zinc-800 px-2 text-zinc-200 hover:bg-zinc-700"
                >
                  Copy
                </.copy_button>
                <.copy_button
                  :if={is_map(@run.structured_output)}
                  id="run-output-copy-json"
                  target="#run-output-json-view"
                  aria-live="polite"
                  class="hidden shrink-0 bg-zinc-800 px-2 text-zinc-200 hover:bg-zinc-700"
                >
                  Copy
                </.copy_button>
              </div>
            </div>
          </header>
          <%!-- Each chunk already carries its trailing newline (the runner
               streams line-by-line via ReadBytes('\n')), so output is one
               pre-formatted block with chunks as inline spans — they
               concatenate and only the real newlines break lines. Block
               elements or template indentation here would double the
               spacing, since <pre> makes all whitespace significant. --%>
          <div id="run-output-raw-view">
            <%!-- The window hasn't been read yet (dead render) — never flash
                 "No output captured." at a run that may have plenty. --%>
            <.loading_state :if={@output_state == :loading} />

            <%!-- The read failed. "No output captured." here would state a fact
                 about the run from a query that never answered. --%>
            <.callout
              :if={@output_state == :error}
              tone={:rose}
              icon="state.warning"
              title="Couldn't load this run's output"
              class="m-4"
            >
              Refresh the page to try again.
            </.callout>

            <%!-- A terminal run that streamed nothing gets one quiet line instead
                 of a 24rem black void (the in-flight min-height stays — more may
                 be coming). --%>
            <p
              :if={
                @output_state == :loaded and not @output_present? and
                  @run.status not in [:sent, :running, :cancelling]
              }
              class="bg-black/60 p-4 font-mono text-xs text-zinc-400"
            >
              No text output was recorded.
            </p>
            <%!-- min-height only while IN FLIGHT (room for chunks to stream into);
                 a terminal run's panel hugs its real output instead of padding a
                 two-line result with a 24rem void. "Load earlier output" prepends
                 into this scroll container; nothing sets `overflow-anchor`, so the
                 browser default (auto) keeps the operator's visible line put while
                 the earlier window is inserted above it. --%>
            <pre
              :if={
                @output_state != :loading and
                  (@output_present? or @run.status in [:sent, :running, :cancelling])
              }
              id="run-output"
              phx-update="stream"
              tabindex="0"
              aria-label="Run text output"
              class={[
                output_pre_classes(),
                @run.status in [:sent, :running, :cancelling] && "min-h-[24rem]"
              ]}
            ><span
                :for={{id, event} <- @streams.events}
                id={id}
                class={event.stream == "stderr" && "text-rose-300"}
              >{event_chunk(event)}</span></pre>
          </div>
          <pre
            :if={is_map(@run.structured_output)}
            id="run-output-json-view"
            tabindex="0"
            aria-label="Formatted JSON output"
            class={["hidden", output_pre_classes()]}
          >{format_json(@run.structured_output)}</pre>
        </div>
      </div>
    </.console_shell>
    """
  end

  # Whether any attention banner renders — the stack's wrapper must vanish with
  # them, or its empty div would double the wrapper's 48px gap.
  defp attention?(run, review, runner_connection) do
    (run.status == :pending_approval and review != nil) or
      (run.status == :cancelled and run.reason_text not in [nil, ""]) or
      run.status == :cancelling or
      run.error_message != nil or
      run.local_audit_failed or
      (run.status in [:sent, :running, :cancelling, :pending] and runner_connection == :offline)
  end

  defp runner_label(%Emisar.Runners.Runner{name: name}) when is_binary(name) and name != "",
    do: name

  defp runner_label(%Emisar.Runners.Runner{hostname: host}) when is_binary(host) and host != "",
    do: host

  # Only reachable from running-sentence copy (the offline event block) — the
  # Runner meta field renders `<.removed_runner>` for a nil association instead.
  defp runner_label(_), do: "a removed runner"

  # Display the generated expiry message consistently on existing runs without
  # rewriting historical records or changing the case of user-written reasons.
  defp cancellation_reason(reason)
       when reason in [
              "approval expired without decision",
              "Approval expired without decision",
              "Approval expired without a decision."
            ],
       do: "Approval expired."

  defp cancellation_reason(reason), do: reason

  # Live connection state of the run's runner (:online | :offline). Keyed
  # on runner_id/account_id — both columns, always loaded — so it survives
  # a non-preloaded {:run_updated, run} broadcast replacing the assign.
  defp runner_connection(%{runner_id: id, account_id: account_id}),
    do: if(Runners.online?(account_id, id), do: :online, else: :offline)

  # `allow` is the implicit happy path — if the run dispatched at all
  # we already know policy let it through. Showing the strip just
  # adds visual noise to every list-of-runs detail page. Surface it
  # only when policy actually intervened (held for approval, denied)
  # or when policy somehow recorded a non-allow without a status flip.
  defp show_policy?(%{policy_decision: nil}), do: false
  defp show_policy?(%{policy_decision: "allow"}), do: false
  defp show_policy?(%{policy_decision: _}), do: true

  # A lone reason needs no separate field label beneath Request details.
  # The keys earn their place the moment a second
  # fact — evidence, the expected outcome, the policy that gated it — joins them.
  defp lone_reason?(run) do
    run.evidence in [nil, ""] and run.expected in [nil, ""] and not show_policy?(run)
  end

  # No point staring at a black terminal for a run that never made it to the
  # runner. Denied / awaiting-approval / refused runs, and a run cancelled while
  # still queued, never produce output; surfacing the panel just signals "broken".
  #
  # An errored run, or one cancelled after dispatch, is the special case: it may
  # have produced output before it stopped (show it) or none at all — "runner
  # disconnected, result never arrived" — so gate it on whether any output was
  # actually persisted. Everything else (sent / running while streaming, success,
  # failed) gets the panel — an empty one is fine because chunks stream in via PubSub.
  defp show_output?(%{status: :cancelled, sent_at: nil}, _output_present?, _output_state),
    do: false

  defp show_output?(%{status: status}, _output_present?, _output_state)
       when status in [:denied, :pending_approval, :pending, :refused],
       do: false

  # Until the window is read, "did this run capture anything?" has no answer —
  # the panel renders so the loading and read-failure states have somewhere to
  # live instead of the whole section silently disappearing.
  defp show_output?(_run, _output_present?, output_state) when output_state != :loaded, do: true

  defp show_output?(%{status: status}, output_present?, :loaded)
       when status in [:error, :cancelled],
       do: output_present?

  defp show_output?(_run, _output_present?, :loaded), do: true

  defp matched_rules_label(nil), do: "—"
  defp matched_rules_label([]), do: "—"
  defp matched_rules_label(rules) when is_list(rules), do: Enum.join(rules, ", ")

  defp run_trail_query(%Runs.ActionRun{request_id: request_id}),
    do: [request_id: request_id]
end
