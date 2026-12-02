defmodule EmisarWeb.DashboardLive do
  use EmisarWeb, :live_view
  alias Emisar.{Accounts, ApiKeys, Approvals, Billing, Catalog, Runners, Runs, SSO}
  alias EmisarWeb.{LiveTable, RunnerInstall, URLHelpers, UserAgent}

  def mount(_params, _session, socket) do
    subject = socket.assigns.current_subject

    # A finance-only member (billing_manager) can't read a single dashboard
    # tile — every operational query returns :unauthorized, so recent_runs is
    # always empty and the first-run checklist ("Get emisar working")
    # leads a dead-end tutorial for runner onboarding they can't perform. Send
    # them to their home base instead. Capability-based, not role-name, so a
    # future narrow finance role inherits the right landing.
    if finance_only?(subject) do
      {:ok,
       push_navigate(socket, to: ~p"/app/#{socket.assigns.current_account}/settings/billing")}
    else
      account_id = socket.assigns.current_account.id

      if connected?(socket) do
        Runs.subscribe_account_runs(account_id)

        # The agents pillar and the checklist's agent step read the key list:
        # a key minted, revoked, or first used elsewhere reflows them.
        if ApiKeys.subject_can_view_api_keys?(subject),
          do: ApiKeys.subscribe_account_api_keys(account_id)

        # Enabling, disabling, or deleting an offline runner (or the retention
        # sweep) moves no presence, yet it moves the pillar and the plan banner.
        if Runners.subject_can_view_runners?(subject),
          do: Runners.subscribe_account_inventory(account_id)

        {:ok, socket |> assign_setup_session() |> load()}
      else
        {:ok, socket |> assign(:page_title, "Dashboard") |> assign(:loading?, true)}
      end
    end
  end

  # Per-socket state of the setup steps that work in place. `load/1` and every
  # refresh leave it alone: a re-read must never mint a second install command,
  # close a step the operator opened, or drop the finished view mid-read.
  defp assign_setup_session(socket) do
    socket
    |> assign(:base_url, URLHelpers.derive_base_url(socket))
    |> assign(:detected_os, UserAgent.platform(get_connect_info(socket, :user_agent)))
    |> assign(:install_command, nil)
    |> assign(:show_troubleshooting?, false)
    |> assign(:new_host_open?, false)
    |> assign(:agent_step_open?, false)
    |> assign(:setup_finished?, false)
  end

  # Can manage billing but can't even view the operational surfaces: among the
  # roles only billing_manager (owners/admins can view runs; operators/viewers
  # can't manage billing), but stated as capabilities so it can't drift.
  defp finance_only?(subject) do
    Billing.subject_can_manage_billing?(subject) and not Runs.subject_can_view_runs?(subject)
  end

  # Durable domain events and real runner joins/leaves can arrive in bursts.
  # One debounce queue coalesces them, while the queued domains keep unrelated
  # dashboard sections from re-querying. Heartbeat-only Presence metadata is
  # ignored.
  def handle_info(%{event: "presence_diff"} = event, socket) do
    change = Runners.normalize_connection_change(event)

    if Runners.connection_topology_changed?(change) do
      {:noreply, schedule_refresh(socket, :runners)}
    else
      {:noreply, socket}
    end
  end

  # A runner re-advertising its catalog over its open connection moves no
  # presence, yet it can complete the checklist's "install a pack" step.
  def handle_info({:catalog_changed, _account_id}, socket),
    do: {:noreply, schedule_refresh(socket, :runners)}

  def handle_info({:runner_inventory_changed, _account_id}, socket),
    do: {:noreply, schedule_refresh(socket, :runners)}

  def handle_info({:run_updated, _run_id}, socket),
    do: {:noreply, schedule_refresh(socket, :runs)}

  def handle_info({:approval_updated, _request_id}, socket),
    do: {:noreply, schedule_refresh(socket, :approvals)}

  def handle_info({:list_changed, :api_key, _event_type, _key_id}, socket),
    do: {:noreply, schedule_refresh(socket, :agents)}

  # Same-role scope change (the shared hook already rebuilt the Subject): the
  # runner-dependent flags and tiles are scope-derived, so take the full load.
  def handle_info(
        {:list_changed, :team, "membership.runner_access_changed", membership_id},
        %{assigns: %{current_subject: %{membership_id: membership_id}}} = socket
      ),
      do: {:noreply, load(socket)}

  # Any other team change (a member removed, a role changed) can move the Team
  # pillar's count and manager facts and the checklist's team step.
  def handle_info({:list_changed, :team, _event_type, _id}, socket),
    do: {:noreply, schedule_refresh(socket, :team)}

  def handle_info(:refresh_dashboard, socket) do
    socket =
      socket.assigns.pending_refreshes
      |> Enum.reduce(socket, &refresh_domain/2)
      |> LiveTable.reload_drained()
      |> assign(:pending_refreshes, [])
      |> assign_current_setup_state()

    {:noreply, socket}
  end

  # The install command's grace period passed with no runner: the wait line
  # turns amber and lists what to check (a joining runner completes step 1
  # first, which hides the line).
  def handle_info(:reveal_troubleshooting, socket),
    do: {:noreply, assign(socket, :show_troubleshooting?, true)}

  # Total catch-all: the badge hooks forward account-topic broadcasts to every
  # authenticated LV, so any other shape must be ignored, not crash.
  def handle_info(_msg, socket), do: {:noreply, socket}

  # Step 2 is sequenced, not locked: an operator can set up the agent before the
  # runner. Rendering only — the bridge installer mints nothing here.
  def handle_event("toggle_agent_step", _params, socket),
    do: {:noreply, update(socket, :agent_step_open?, &(not &1))}

  # Every runner is offline and the operator wants a fresh host instead. The
  # command mints on the first open only; `RunnerInstall.mint_command/2`
  # re-checks the install permission at the context boundary.
  def handle_event("toggle_new_host_install", _params, socket) do
    socket =
      if socket.assigns.new_host_open? or not socket.assigns.can_install_runners?,
        do: socket,
        else: ensure_install_command(socket)

    {:noreply, update(socket, :new_host_open?, &(not &1))}
  end

  # The first run landed while this page was open; the operator has seen it and
  # moves on to the normal dashboard.
  def handle_event("dismiss_setup", _params, socket),
    do: {:noreply, assign(socket, :setup_finished?, false)}

  defp schedule_refresh(socket, domain) do
    socket
    |> assign(:pending_refreshes, Enum.uniq([domain | socket.assigns.pending_refreshes]))
    |> LiveTable.schedule_reload(:refresh_dashboard)
  end

  defp load(socket) do
    subject = socket.assigns.current_subject
    # Tolerate {:error, :unauthorized} per tile — a billing_manager (or any
    # future narrow role) still gets a rendering dashboard rather than a crashed
    # landing page. The raw read results are kept alongside the collapsed lists:
    # an empty list only means "genuinely empty account" when its read verifiably
    # succeeded, so the first-run checklist refuses to activate on unverified
    # emptiness and every tile renders its own read failure instead of a zero.
    runner_access = Runners.runner_access_facts_for_subject(subject)

    socket
    |> assign(:page_title, "Dashboard")
    |> assign(:loading?, false)
    |> assign(:reload_scheduled?, false)
    |> assign(:pending_refreshes, [])
    |> assign(:setup_reads, %{})
    # Only the first-run fleet read answers these; the counted path past the
    # first run never renders the checklist steps that ask.
    |> assign(:actions_advertised?, false)
    |> assign(:actions_count, 0)
    |> assign(:offline_runners, [])
    |> refresh_agents()
    |> refresh_billing()
    |> assign(:team_security, team_security(subject))
    |> assign(:sso_enabled?, sso_enabled?(subject))
    |> assign(:can_view_runners?, Runners.subject_can_view_runners?(subject))
    |> assign(:has_runner_access?, runner_access.has_access?)
    |> assign(:has_full_runner_access?, runner_access.full_access?)
    |> assign(:can_view_runs?, Runs.subject_can_view_runs?(subject))
    |> assign(:can_view_agents?, ApiKeys.subject_can_view_api_keys?(subject))
    |> assign(:can_view_approvals?, Approvals.subject_can_view_approvals?(subject))
    # The checklist's three capability flags belong with their siblings here, on
    # the full load, not on every refresh: they answer questions about the
    # SUBJECT, which no run/approval/topology event changes. It also keeps a
    # refresh cheap — `subject_can_install_runners?/1` reads the member's runner
    # access from the database, so re-asking it per event put two extra queries
    # on every burst. Rendering only; the mint itself re-reads access at the
    # mutation boundary, which is the check that matters.
    |> assign(:can_install_runners?, Runners.subject_can_install_runners?(subject))
    |> assign(:can_issue_agent_key?, ApiKeys.subject_can_issue_quick_key?(subject))
    |> assign(:can_invite_members?, Accounts.subject_can_manage_team?(subject))
    # Runs first: `refresh_runners/1` picks the cheap counted fleet read once a
    # run exists, and only an account that has never run anything pays for the
    # whole scoped fleet plus its advertised actions.
    |> refresh_runs()
    |> refresh_runners()
    |> refresh_approvals()
    |> assign_current_setup_state()
  end

  # The plan banner counts the account's enabled runners, so a registration,
  # removal, enable, or disable that moves that count re-reads billing with the
  # pillar; a reconnect, which moves nothing billing shows, doesn't pay for it.
  # The pillar's total keeps disabled runners, so it can't stand in here.
  defp refresh_domain(:runners, socket) do
    active = socket.assigns.runners_active
    socket = refresh_runners(socket)

    if socket.assigns.runners_active == active, do: socket, else: refresh_billing(socket)
  end

  defp refresh_domain(:runs, socket), do: refresh_runs(socket)
  defp refresh_domain(:approvals, socket), do: refresh_approvals(socket)
  defp refresh_domain(:agents, socket), do: refresh_agents(socket)

  defp refresh_domain(:team, socket),
    do: assign(socket, :team_security, team_security(socket.assigns.current_subject))

  defp refresh_agents(socket) do
    posture_read = ApiKeys.summarize_agent_posture(socket.assigns.current_subject)

    socket
    |> assign(:agents, agents_summary(posture_read))
    |> put_setup_read(:api_keys, posture_read)
  end

  defp refresh_billing(socket) do
    summary =
      Billing.billing_summary(socket.assigns.current_account, socket.assigns.current_subject)

    assign(socket, :billing, unwrap_ok(summary))
  end

  defp refresh_runners(socket) do
    if socket.assigns[:recent_runs] in [nil, []] do
      refresh_setup_fleet(socket)
    else
      refresh_fleet_counts(socket)
    end
  end

  # First run only. The checklist's "ask your agent to run an action" step needs
  # the ONLINE runners' advertised actions, so this path reads the shared fleet
  # — one read serving both the pillar's two integers and the ids the catalog
  # lookup needs.
  defp refresh_setup_fleet(socket) do
    subject = socket.assigns.current_subject
    runners_read = Runners.list_all_runners_for_account(subject, preload: [:online?])
    runners = list_or_empty(runners_read)

    # Only a currently ONLINE runner's advertised actions are dispatchable —
    # catalog rows left behind by an offline runner can't back the checklist's
    # "ask your agent to run an action" step. The readiness projection owns
    # what "online" means (a disabled runner never counts), so the checklist and
    # the fleet pillar can't drift from the runners page.
    readiness = Enum.map(runners, &Runners.runner_readiness/1)
    online_runner_ids = for %{connection: %{state: :online}} = r <- readiness, do: r.runner_id
    actions_read = Catalog.action_scope_risks_for_runner_ids(online_runner_ids, subject)

    actions_count =
      case actions_read do
        {:ok, action_risks} -> map_size(action_risks)
        _ -> 0
      end

    fleet_counts = %{
      total: length(runners),
      active: Enum.count(readiness, &(&1.connection.state != :disabled)),
      online: length(online_runner_ids),
      offline: Enum.count(readiness, &(&1.connection.state == :offline))
    }

    socket
    |> assign_fleet_counts(fleet_counts, read_ok?(runners_read))
    |> assign(:actions_advertised?, actions_count > 0)
    |> assign(:actions_count, actions_count)
    |> assign(:offline_runners, offline_runners(runners, readiness))
    |> put_setup_read(:runners, runners_read)
    |> put_setup_read(:actions, actions_read)
  end

  # The installed-but-not-connected hosts step 1 names — offline, or registered
  # and never connected — most recently seen first. A handful is enough to
  # recognize the fleet; the runners page lists the rest.
  @offline_runners_shown 5

  defp offline_runners(runners, readiness) do
    runners
    |> Enum.zip(readiness)
    |> Enum.filter(fn {_runner, r} -> r.connection.state in [:offline, :pending] end)
    |> Enum.map(fn {runner, _r} ->
      %{id: runner.id, name: runner.name, last_seen_at: last_seen_at(runner)}
    end)
    |> Enum.sort_by(&(&1.last_seen_at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
    |> Enum.take(@offline_runners_shown)
  end

  defp last_seen_at(runner), do: runner.last_disconnected_at || runner.last_connected_at

  # Past the first run the checklist can never render (`show_setup?` requires an
  # empty `recent_runs`), so neither of its inputs is read: the pillar's two
  # integers are counted in the DATABASE, the way the runners index asks, rather
  # than materializing the whole scoped fleet and then reading one catalog row
  # per (online runner x advertised action) to answer a boolean nobody displays
  # — on every dashboard load and every debounced topology burst, per socket.
  defp refresh_fleet_counts(socket) do
    fleet_read = Runners.fetch_fleet_status(socket.assigns.current_subject)
    counts = fleet_counts_or_zero(fleet_read)

    socket
    |> assign_fleet_counts(counts, read_ok?(fleet_read))
    |> put_setup_read(:runners, fleet_read)
  end

  defp fleet_counts_or_zero({:ok, fleet}), do: fleet.counts
  defp fleet_counts_or_zero(_error), do: %{total: 0, active: 0, online: 0, offline: 0}

  defp assign_fleet_counts(socket, counts, read_ok?) do
    socket
    |> assign(:runners_total, counts.total)
    |> assign(:runners_active, counts.active)
    |> assign(:runners_connected, counts.online)
    |> assign(:runners_offline, counts.offline)
    |> assign(:runners_error?, not read_ok?)
  end

  defp refresh_runs(socket) do
    subject = socket.assigns.current_subject

    # :api_key so the source badge names the actual agent ("Claude Code -
    # on-call"), same as the runs page — not the generic "MCP / LLM".
    recent_runs_read =
      Runs.list_recent_runs(subject,
        limit: 8,
        count: false,
        preload: [:runner, :attribution]
      )

    recent_runs = list_or_empty(recent_runs_read)

    socket
    |> assign(:recent_runs, recent_runs)
    |> assign(:recent_runs_error?, not read_ok?(recent_runs_read))
    # The header digest describes the rows below it, so it is derived from the
    # very list that renders — never a second, wider read (§7.36).
    |> assign(:shown_run_stats, Runs.summarize_runs(recent_runs))
    |> put_setup_read(:recent_runs, recent_runs_read)
  end

  defp refresh_approvals(socket) do
    read =
      Approvals.list_pending_approval_requests(socket.assigns.current_subject,
        view: :needs_decision,
        page: [limit: 5],
        count: false
      )

    socket
    |> assign(:pending_approvals, list_or_empty(read))
    |> assign(:pending_approvals_error?, not read_ok?(read))
  end

  defp put_setup_read(socket, name, result) do
    setup_reads = Map.put(socket.assigns.setup_reads, name, read_ok?(result))
    assign(socket, :setup_reads, setup_reads)
  end

  # First-run: until the account has actually RUN something, the dashboard's job
  # is onboarding — an ordered checklist that runs all the way to the first run
  # (connect a runner, connect an agent, then ask the agent to run one) — not
  # posture over data that doesn't exist yet. It stays through the "both
  # connected, nothing run" phase, where its third step is the run itself, and
  # hands off to the pillars the moment a run lands.
  # Sequenced, not locked: any step stays clickable in any order.
  # This is the only part of the checklist a refresh can change; the steps'
  # capability flags are assigned once by `load/1`.
  #
  # A run landing while the checklist is OPEN keeps it on screen as the finished
  # view (step 3 lists the runs) until the operator dismisses it; the next mount
  # starts from `show_setup?` alone, so the rule above is unchanged.
  defp assign_current_setup_state(socket) do
    show_setup? =
      socket.assigns.has_runner_access? and socket.assigns.recent_runs == [] and
        (socket.assigns.has_full_runner_access? or socket.assigns.runners_total > 0) and
        Enum.all?(socket.assigns.setup_reads, fn {_key, ok?} -> ok? end)

    finished? =
      socket.assigns.setup_finished? or
        (socket.assigns[:show_setup?] == true and socket.assigns.recent_runs != [])

    socket
    |> assign(:show_setup?, show_setup?)
    |> assign(:setup_finished?, finished?)
    |> maybe_mint_install()
  end

  # Step 1 of a fleet with no runner at all shows the install one-liner in
  # place. Mint on the live socket only (`load/1` never runs on the dead
  # render), once per socket, and only for a subject who may install runners.
  # Console mints share the enrollment key ring, which caps and evicts unused
  # auto-generated keys, so a re-opened dashboard can't pile them up.
  defp maybe_mint_install(%{assigns: assigns} = socket) do
    if assigns.show_setup? and assigns.can_install_runners? and fresh_fleet?(assigns),
      do: ensure_install_command(socket),
      else: socket
  end

  defp fresh_fleet?(assigns), do: assigns.runners_connected == 0 and assigns.offline_runners == []

  defp ensure_install_command(%{assigns: %{install_command: nil}} = socket) do
    {command, _key_id} =
      RunnerInstall.mint_command(socket.assigns.current_subject, socket.assigns.base_url)

    Process.send_after(self(), :reveal_troubleshooting, RunnerInstall.troubleshoot_after_ms())
    assign(socket, :install_command, command)
  end

  defp ensure_install_command(socket), do: socket

  # A read counts as verified only when it returned its ok shape — anything
  # else (an unauthorized tile) is unavailable data, never an empty account.
  defp read_ok?({:ok, _}), do: true
  defp read_ok?({:ok, _, _}), do: true
  defp read_ok?(_), do: false

  # The LLM-agents pillar's live facts: the account-wide posture over every
  # visible MCP key (never one list page), read the way the agents page reads
  # its keys. The pillar counts the keys an agent can still authenticate with,
  # so an account left holding only revoked or expired credentials falls back to
  # the connect invitation. An unavailable read shows the same empty pillar.
  defp agents_summary({:ok, posture}) do
    %{
      total: posture.live,
      connected: posture.connected,
      active_today: posture.active_today,
      last_call_at: posture.last_call_at
    }
  end

  defp agents_summary(_unavailable),
    do: %{total: 0, connected: 0, active_today: 0, last_call_at: nil}

  # The team tile's facts, or :unavailable when the read fails — so it shows "—"
  # rather than a misleading "0 / 0" that reads as an empty team. Accounts owns
  # the account-wide aggregate and the enforcement state; the dashboard never
  # recombines raw settings with a per-page membership tally, which read falsely
  # reassuring on a team past its first page.
  defp team_security(subject) do
    case Accounts.fetch_team_security_facts(subject) do
      {:ok, facts} -> facts
      {:error, _reason} -> :unavailable
    end
  end

  # SSO owns "is this account federated?" — a denied read reads as not connected,
  # which is what the pillar's enable-vs-manage pitch already assumes.
  defp sso_enabled?(subject) do
    case SSO.fetch_account_connection_facts(subject) do
      {:ok, %{enabled?: enabled?}} -> enabled?
      {:error, _reason} -> false
    end
  end

  defp unwrap_ok({:ok, value}), do: value
  defp unwrap_ok(_), do: nil

  def render(assigns) do
    ~H"""
    <.console_shell
      chrome={@shell_chrome}
      current_membership={@current_membership}
      current_subject={@current_subject}
      current_account={@current_account}
      section={:dashboard}
      width={:table}
    >
      <:title>Dashboard</:title>

      <.loading_state :if={@loading?} />

      <.live_dashboard
        :if={not @loading?}
        pending_approvals_count={@shell_chrome.pending_approvals_count}
        pending_packs_count={@shell_chrome.pending_packs_count}
        runners_total={@runners_total}
        runners_connected={@runners_connected}
        runners_offline={@runners_offline}
        runners_error?={@runners_error?}
        actions_advertised?={@actions_advertised?}
        pending_approvals={@pending_approvals}
        pending_approvals_error?={@pending_approvals_error?}
        recent_runs={@recent_runs}
        recent_runs_error?={@recent_runs_error?}
        shown_run_stats={@shown_run_stats}
        agents={@agents}
        billing={@billing}
        can_manage_billing={Billing.subject_can_manage_billing?(@current_subject)}
        team_security={@team_security}
        sso_enabled?={@sso_enabled?}
        can_manage_sso?={SSO.subject_can_manage_sso?(@current_subject)}
        current_account={@current_account}
        can_view_runners?={@can_view_runners?}
        has_runner_access?={@has_runner_access?}
        has_full_runner_access?={@has_full_runner_access?}
        can_view_runs?={@can_view_runs?}
        can_view_agents?={@can_view_agents?}
        can_view_approvals?={@can_view_approvals?}
        show_setup?={@show_setup?}
        setup_finished?={@setup_finished?}
        actions_count={@actions_count}
        offline_runners={@offline_runners}
        install_command={@install_command}
        show_troubleshooting?={@show_troubleshooting?}
        new_host_open?={@new_host_open?}
        agent_step_open?={@agent_step_open?}
        base_url={@base_url}
        detected_os={@detected_os}
        can_install_runners?={@can_install_runners?}
        can_issue_agent_key?={@can_issue_agent_key?}
        can_invite_members?={@can_invite_members?}
      />
    </.console_shell>
    """
  end

  # The dashboard is the product's three pillars — Runners, AI agents, Team
  # (the three main jobs: connect hosts, connect agents, onboard people) — then
  # the escape hatch when it fires, then activity:
  #
  #   1. The three pillar cards — ALWAYS, and FIRST. Each carries live state
  #      for the operator who has it set up, and becomes the guided
  #      create/onboard CTA at zero. The onboarding checklist IS the pillars'
  #      zero states — a new account reads its three next steps off the same
  #      surface a veteran reads fleet posture from, and cards graduate one by
  #      one as steps land.
  #   2. Banners (billing lifecycle, plan-at-limit, packs pending) — only when
  #      bad, and AFTER the numbers: the stat row is the dashboard's identity,
  #      so orientation leads and attention follows (founder call — an alert
  #      wedged between the title and the numbers read as the page's content).
  #   3. Pending approvals (amber) — only when a decision actually waits.
  #      Approvals is the escape hatch, not the centerpiece: most actions are
  #      read-only and never gate, so this surface earns space only when live.
  #   4. Recent runs — the activity proof, with a digest of the shown runs in its header.
  attr :runners_connected, :integer, required: true
  attr :runners_offline, :integer, required: true
  attr :runners_total, :integer, required: true
  attr :runners_error?, :boolean, required: true
  attr :actions_advertised?, :boolean, required: true
  attr :pending_approvals, :list, required: true
  attr :pending_approvals_count, :integer, required: true
  attr :pending_approvals_error?, :boolean, required: true
  attr :recent_runs, :list, required: true
  attr :recent_runs_error?, :boolean, required: true
  attr :shown_run_stats, :map, required: true
  attr :agents, :map, required: true
  attr :billing, :map, required: true
  attr :can_manage_billing, :boolean, default: false
  attr :team_security, :any, required: true
  attr :sso_enabled?, :boolean, required: true
  attr :can_manage_sso?, :boolean, required: true
  attr :pending_packs_count, :integer, default: 0
  attr :current_account, :map, required: true
  attr :can_view_runners?, :boolean, default: true
  attr :has_runner_access?, :boolean, default: true
  attr :has_full_runner_access?, :boolean, default: true
  attr :can_view_runs?, :boolean, default: true
  attr :can_view_agents?, :boolean, default: true
  attr :can_view_approvals?, :boolean, default: true
  attr :show_setup?, :boolean, default: false
  attr :setup_finished?, :boolean, default: false
  attr :actions_count, :integer, default: 0
  attr :offline_runners, :list, default: []
  attr :install_command, :any, default: nil
  attr :show_troubleshooting?, :boolean, default: false
  attr :new_host_open?, :boolean, default: false
  attr :agent_step_open?, :boolean, default: false
  attr :base_url, :string, default: nil
  attr :detected_os, :atom, default: :linux
  attr :can_install_runners?, :boolean, default: false
  attr :can_issue_agent_key?, :boolean, default: false
  attr :can_invite_members?, :boolean, default: false

  defp live_dashboard(assigns) do
    ~H"""
    <%!-- FIRST-RUN: three equal side-by-side CTAs implied three parallel jobs,
         but the product does nothing until a runner AND an agent are connected
         — team is genuinely optional. The zero state is an ordered checklist
         to the first gated run instead; it self-replaces with the pillars the
         moment anything has run. --%>
    <.setup_checklist
      :if={@show_setup? or @setup_finished?}
      finished?={@setup_finished?}
      runners_connected={@runners_connected}
      actions_advertised?={@actions_advertised?}
      actions_count={@actions_count}
      offline_runners={@offline_runners}
      install_command={@install_command}
      show_troubleshooting?={@show_troubleshooting?}
      new_host_open?={@new_host_open?}
      agent_step_open?={@agent_step_open?}
      base_url={@base_url}
      detected_os={@detected_os}
      agents_connected={@agents.connected}
      team_total={if is_map(@team_security), do: @team_security.mfa_total, else: 0}
      recent_runs={@recent_runs}
      current_account={@current_account}
      can_install_runners?={@can_install_runners?}
      can_issue_agent_key?={@can_issue_agent_key?}
      can_invite_members?={@can_invite_members?}
    />

    <%!-- The three pillars. Grid order = the onboarding order (host → agent →
         people); a pillar the role can't act on is dropped rather than rendered
         as a dead CTA. --%>
    <div
      :if={not (@show_setup? or @setup_finished?)}
      class="grid grid-cols-1 gap-8 pt-2 sm:grid-cols-3 sm:gap-10"
    >
      <.runners_pillar
        :if={@can_view_runners?}
        connected={@runners_connected}
        offline={@runners_offline}
        total={@runners_total}
        read_failed?={@runners_error?}
        has_runner_access?={@has_runner_access?}
        has_full_runner_access?={@has_full_runner_access?}
        current_account={@current_account}
      />
      <.agents_pillar :if={@can_view_agents?} agents={@agents} current_account={@current_account} />
      <.team_pillar
        team_security={@team_security}
        sso_enabled?={@sso_enabled?}
        can_manage_sso?={@can_manage_sso?}
        current_account={@current_account}
      />
    </div>

    <.subscription_banner
      entitlement_state={@billing.entitlement_state}
      status={@billing.subscription_status}
      scheduled_action={@billing.scheduled_change_action}
      scheduled_effective_at={@billing.scheduled_change_effective_at || @billing.current_period_end}
      class="mt-10"
    >
      <:cta :if={@can_manage_billing}>
        <.button
          variant={:secondary}
          size={:sm}
          navigate={~p"/app/#{@current_account}/settings/billing"}
        >
          Manage billing
        </.button>
      </:cta>
    </.subscription_banner>
    <.plan_limit_banner
      :if={runner_headroom_warn?(@billing)}
      billing={@billing}
      current_account={@current_account}
    />
    <.packs_pending_banner
      :if={@pending_packs_count > 0}
      count={@pending_packs_count}
      current_account={@current_account}
    />

    <%!-- A failed approvals read would otherwise be indistinguishable from the
         zero state below, hiding held actions entirely — so it keeps the
         section and says the queue is unknown. --%>
    <section :if={@can_view_approvals? and @pending_approvals_error?} class="pt-6">
      <.section_header title="Awaiting review" />
      <.empty_state
        variant={:hint}
        tone={:danger}
        icon="state.warning"
        title="Couldn't load pending approvals"
      >
        A held action may still be waiting. Refresh the page, or open Approvals to check.
      </.empty_state>
    </section>

    <%!-- The escape hatch, only when it's live: a run held on a human decision
         is an agent blocked right now. Zero pending renders nothing — silence
         is the confirmation. Same content-on-canvas grammar as Recent runs —
         amber stays on the STATUS (the dot, the waiting count), never a boxed
         wash: approvals earn attention, not the centerpiece. --%>
    <section :if={@pending_approvals != [] and not @pending_approvals_error?} class="pt-6">
      <.section_header title="Awaiting review" actions_align={:baseline}>
        <:badge>
          <span class="text-xs tabular-nums text-amber-300">
            {@pending_approvals_count} {pending_decision_label(@pending_approvals_count)}
          </span>
        </:badge>
        <:actions>
          <.link
            navigate={~p"/app/#{@current_account}/approvals"}
            class="group text-xs font-medium text-brand-400 hover:text-brand-300"
          >
            Review all <.cta_arrow class="ml-0.5 h-3 w-3" />
          </.link>
        </:actions>
      </.section_header>
      <ul class="divide-y divide-zinc-800/70 border-t border-zinc-800/70">
        <li :for={request <- @pending_approvals}>
          <.link
            navigate={~p"/app/#{@current_account}/approvals/#{request.id}"}
            class="group -mx-2 flex items-center gap-3 rounded-md px-2 py-3.5 transition hover:bg-white/[0.04]"
          >
            <.status_dot tone={:amber} size={:md} />
            <div class="min-w-0 flex-1">
              <%!-- The same name the approvals queue shows: reading `action_id`
                   straight off the context printed a bare "—" for every runbook
                   execution, which carries a runbook title instead. --%>
              <div class="break-all font-mono text-sm text-zinc-200 sm:truncate">
                {Approvals.request_name(request) || "—"}
              </div>
              <div class="truncate text-xs text-zinc-400">
                <.local_time
                  id={"dash-pending-#{request.id}"}
                  value={request.requested_at}
                  mode={:relative}
                />
                <span :if={request.reason && request.reason != ""}>· {request.reason}</span>
              </div>
            </div>
            <.cta_arrow class="h-3.5 w-3.5 shrink-0 text-zinc-500 group-hover:text-brand-400" />
          </.link>
        </li>
      </ul>
    </section>

    <%!-- Recent runs — the activity proof, full width, with a digest of the
         shown runs as the header's quiet annotation (no runs, no digest, not a
         hero zero). No parallel "activity" mirror; that's the audit page. --%>
    <%!-- Recent runs sits DIRECTLY on the canvas — a section title, a quiet
         digest, and borderless rows under a single hairline. The activity feed
         is content, not a framed widget. --%>
    <section :if={@can_view_runs? and not (@show_setup? or @setup_finished?)} class="pt-6">
      <.section_header title="Recent runs" actions_align={:baseline}>
        <:badge :if={@shown_run_stats.total > 0}>
          <%!-- The digest quantifies THESE rows, not a 24h window (§7.36). The
               window read said "5 in the last 24h · 100% success" directly above
               a list that also carried older runs and a cancelled one — a summary
               that describes a different set than the collection it annotates is
               worse than none. `summarize_runs/1` applies the domain's own
               outcome split to the rows being rendered, so the two cannot drift. --%>
          <span class="text-xs text-zinc-400">
            <span class="tabular-nums">
              {@shown_run_stats.total} {if @shown_run_stats.total == 1,
                do: "run",
                else: "runs"} shown
            </span>
            <span :if={@shown_run_stats.success_rate} class="tabular-nums">
              · {@shown_run_stats.success_rate}% success
            </span>
            <span :if={@shown_run_stats.failed > 0} class="tabular-nums text-amber-300">
              · {@shown_run_stats.failed} failed
            </span>
          </span>
        </:badge>
        <%!-- The runs section renders only once a run exists (the checklist owns
             the whole path to the first run), so this always resolves. --%>
        <:actions>
          <.link
            navigate={~p"/app/#{@current_account}/runs"}
            class="group text-xs font-medium text-brand-400 hover:text-brand-300"
          >
            View all <.cta_arrow class="ml-0.5 h-3 w-3" />
          </.link>
        </:actions>
      </.section_header>

      <%!-- The runs read failed, so the empty feed below would claim nothing has
           run. Say the read failed instead. --%>
      <.empty_state
        :if={@recent_runs_error?}
        variant={:hint}
        tone={:danger}
        icon="state.warning"
        title="Couldn't load recent runs"
      >
        Runs may exist even though none are shown. Refresh the page, or open Runs to check.
      </.empty_state>

      <ul
        :if={not @recent_runs_error? and @recent_runs != []}
        class="divide-y divide-zinc-800/70 border-t border-zinc-800/70"
      >
        <li :for={run <- @recent_runs}>
          <.run_row
            run={run}
            show_runner
            show_source
            padding="-mx-2 px-2 py-3.5"
            current_account={@current_account}
          />
        </li>
      </ul>
      <p
        :if={not @recent_runs_error? and @recent_runs == []}
        class="mt-3 text-sm text-zinc-400"
      >
        No recent runs.
      </p>
    </section>
    """
  end

  defp pending_decision_label(1), do: "pending decision"
  defp pending_decision_label(_count), do: "pending decisions"

  # Dashboard tiles want a plain list, not a paginator tuple — they don't show
  # Prev/Next. The empty list is only ever the RENDER shape: every caller pairs
  # it with `read_ok?/1` so a failed read renders its own error state instead of
  # the tile's "nothing waiting".
  defp list_or_empty({:ok, list, _meta}), do: list
  defp list_or_empty({:ok, list}) when is_list(list), do: list
  defp list_or_empty(_), do: []

  # -- The three pillars ------------------------------------------------
  #
  # Naked typography on the canvas — ONE language in every state, so a fresh,
  # a half-set-up, and a full account read as the same design (not a card grid
  # grafted onto the naked stats). LIVE: the big tabular fact + a one-line
  # posture (tone rides the status dot; the line speaks up only for amber/rose
  # — healthy stays quiet). ZERO: the SAME naked shape, the fact slot becoming
  # a guided invitation over a brand action line. Onboarding IS the dashboard's
  # empty state, never a separate wizard that goes stale.

  # -- First-run setup checklist ---------------------------------------

  # The zero state's onboarding: an ORDERED path to the first run where each
  # step does its work IN PLACE — the runner one-liner, the MCP bridge
  # installer, the example prompt — and closes by itself when its live fact
  # lands (runner presence, the agent key's first call, the first run).
  # Sequenced, not locked: step 2 can open early. A step not reached shows only
  # its title, and an open step answers its one question in one sentence; the
  # rest is a docs link.
  # Completion is capability-based, not row-based: a runner that is online
  # (not a stored row for an offline host), a key an agent has authenticated
  # with (not one merely issued) — so the run step never points at a run that
  # cannot succeed.
  attr :finished?, :boolean, required: true
  attr :runners_connected, :integer, required: true
  attr :actions_advertised?, :boolean, required: true
  attr :actions_count, :integer, required: true
  attr :offline_runners, :list, required: true
  attr :install_command, :any, required: true
  attr :show_troubleshooting?, :boolean, required: true
  attr :new_host_open?, :boolean, required: true
  attr :agent_step_open?, :boolean, required: true
  attr :base_url, :string, required: true
  attr :detected_os, :atom, required: true
  attr :agents_connected, :integer, required: true
  attr :team_total, :integer, required: true
  attr :recent_runs, :list, required: true
  attr :current_account, :map, required: true
  attr :can_install_runners?, :boolean, default: false
  attr :can_issue_agent_key?, :boolean, default: false
  attr :can_invite_members?, :boolean, default: false

  defp setup_checklist(assigns) do
    runner_done? = assigns.runners_connected > 0
    agent_done? = assigns.agents_connected > 0

    current_step =
      cond do
        assigns.finished? -> nil
        runner_done? and agent_done? -> 3
        runner_done? -> 2
        true -> 1
      end

    assigns =
      assigns
      |> assign(:runner_done?, runner_done?)
      |> assign(:agent_done?, agent_done?)
      |> assign(:current_step, current_step)
      |> assign(:done_count, Enum.count([runner_done?, agent_done?, assigns.finished?], & &1))
      |> assign(:shown_runs, Enum.take(assigns.recent_runs, 5))
      |> assign(
        :agent_open?,
        not agent_done? and
          (current_step == 2 or (current_step == 1 and assigns.agent_step_open?))
      )

    ~H"""
    <section id="setup-checklist" class="pt-2">
      <.section_header title={if @finished?, do: "You're set up", else: "Get emisar working"}>
        <:badge :if={@done_count > 0}>
          <span class="text-xs tabular-nums text-brand-300">{@done_count} of 3 done</span>
        </:badge>
        <:subtitle>
          <%= if @finished? do %>
            Ask your agent for anything your packs can do. Risky actions wait for approval.
          <% else %>
            Let your AI agent work on your servers without SSH keys. Setup takes about 5 minutes.
            <.doc_link href={~p"/docs/architecture"}>How it works</.doc_link>
          <% end %>
        </:subtitle>
      </.section_header>

      <ol class="divide-y divide-zinc-800/70 border-t border-zinc-800/70">
        <.setup_step
          id="setup-step-runner"
          number={1}
          state={step_state(1, @current_step, @runner_done?)}
          title={
            if @current_step == 1 and @offline_runners != [],
              do: "Bring a runner online",
              else: "Connect a runner"
          }
        >
          <:summary :if={@runner_done?}>
            {runners_connected_text(@runners_connected, @actions_count)}
          </:summary>
          <:action :if={@runner_done?}>
            <.step_view_link navigate={~p"/app/#{@current_account}/runners"}>View</.step_view_link>
          </:action>
          <:body :if={@current_step == 1 and @offline_runners == []}>
            <.runner_install_block
              :if={@can_install_runners?}
              id="setup-runner-install-command"
              install_command={@install_command}
            />
            <.connection_status
              id="setup-runner-status"
              state={if @show_troubleshooting?, do: :delayed, else: :waiting}
              title={
                if @show_troubleshooting?,
                  do: "Still waiting for your runner",
                  else: "Waiting for your runner"
              }
            >
              <%= if @show_troubleshooting? do %>
                If you've run the install command, check these on the host:
              <% else %>
                This step finishes by itself when the runner connects.
              <% end %>
              <:details :if={@show_troubleshooting?}>
                <.steps>
                  <:step>
                    Confirm the host can connect to <code class="break-all font-mono text-zinc-300">{@base_url}</code>.
                  </:step>
                  <:step>Make sure you copied and ran the complete command.</:step>
                  <:step>
                    Check the installer's output for errors. If installation finished, run <code class="font-mono text-zinc-300">sudo emisar doctor</code>.
                  </:step>
                </.steps>
                <p class="mt-3 text-sm">
                  <.doc_link href={~p"/docs/runner-fleet" <> "#never-appears"}>Troubleshooting</.doc_link>
                </p>
              </:details>
            </.connection_status>
          </:body>
          <:body :if={@current_step == 1 and @offline_runners != []}>
            <p class="text-sm leading-relaxed text-zinc-400">
              Your runners are installed, but none of them is connected right now.
            </p>
            <ul class="divide-y divide-zinc-800/70 border-y border-zinc-800/70">
              <li :for={runner <- @offline_runners}>
                <.link
                  navigate={~p"/app/#{@current_account}/runners/#{runner.id}"}
                  class="-mx-2 flex items-center gap-2.5 rounded-md px-2 py-2.5 text-sm transition hover:bg-white/[0.04]"
                >
                  <.status_dot tone={:neutral} />
                  <span class="min-w-0 truncate font-mono text-zinc-200">{runner.name}</span>
                  <span class="ml-auto shrink-0 text-xs text-zinc-400">
                    <%= if runner.last_seen_at do %>
                      last seen
                      <.local_time
                        id={"setup-offline-#{runner.id}"}
                        value={runner.last_seen_at}
                        mode={:relative}
                      />
                    <% else %>
                      never connected
                    <% end %>
                  </span>
                </.link>
              </li>
            </ul>
            <.code_line
              id="setup-runner-doctor"
              label="Check the runner on its host"
              value="sudo emisar doctor"
              prompt
            />
            <.connection_status id="setup-runner-status" title="Waiting for a runner to connect">
              If the service is stopped, restart it with systemd on Linux, launchd on macOS, or your container supervisor.
              <.link href={~p"/docs/runner-cli#connect"} class="text-brand-400 hover:text-brand-300">Runner service commands</.link>
            </.connection_status>
            <%!-- The house lazy-reveal: the summary click mints the key once
                 (server-owned `open`), the same as the AI agents page's manual
                 setup. --%>
            <.disclosure
              :if={@can_install_runners?}
              id="setup-new-host"
              size={:md}
              open={@new_host_open?}
              summary_click="toggle_new_host_install"
            >
              <:summary><span class="font-medium">Install on a new host instead</span></:summary>
              <div class="space-y-5">
                <.runner_install_block
                  id="setup-new-host-install-command"
                  install_command={@install_command}
                />
              </div>
            </.disclosure>
          </:body>
        </.setup_step>

        <.setup_step
          id="setup-step-agent"
          number={2}
          state={step_state(2, @current_step, @agent_done?)}
          title="Connect your AI agent"
        >
          <:summary :if={@agent_done?}>
            {@agents_connected} {if @agents_connected == 1, do: "agent", else: "agents"} connected.
          </:summary>
          <:action :if={@agent_done?}>
            <.step_view_link navigate={~p"/app/#{@current_account}/agents"}>View</.step_view_link>
          </:action>
          <:action :if={not @agent_done? and @current_step == 1 and @can_issue_agent_key?}>
            <.button
              type="button"
              variant={:ghost}
              size={:md}
              class="-mr-3"
              aria-expanded={to_string(@agent_step_open?)}
              phx-click="toggle_agent_step"
            >
              {if @agent_step_open?, do: "Hide", else: "Set up now"}
            </.button>
          </:action>
          <:body :if={@agent_open?}>
            <.agent_install_block
              :if={@can_issue_agent_key?}
              base_url={@base_url}
              detected_os={@detected_os}
            />
            <.connection_status id="setup-agent-status" title="Waiting for your agent">
              This step finishes when your agent makes its first call.
            </.connection_status>
            <p :if={@can_issue_agent_key?} class="text-sm text-zinc-400">
              Using Claude.ai, ChatGPT, or a sandbox?
              <.link
                navigate={~p"/app/#{@current_account}/agents/connect"}
                class="group font-medium text-brand-400 hover:text-brand-300"
              >
                See all ways to connect&nbsp;<.cta_arrow class="ml-0.5 h-3 w-3" />
              </.link>
            </p>
          </:body>
        </.setup_step>

        <%!-- Step 3 makes the first run possible, then spells out the exact
             words to send. A connected runner with no advertised actions needs
             a pack before the example prompt can work. --%>
        <.setup_step
          id="setup-step-run"
          number={3}
          state={step_state(3, @current_step, @finished?)}
          title={
            if @current_step == 3 and not @actions_advertised?,
              do: "Install a pack from the catalog",
              else: "Run your first check"
          }
        >
          <:summary :if={@finished?}>Your first runs are in.</:summary>
          <:action :if={@finished?}>
            <.step_view_link navigate={~p"/app/#{@current_account}/runs"}>
              View all runs
            </.step_view_link>
          </:action>
          <:body :if={@finished?}>
            <ul class="divide-y divide-zinc-800/70 border-y border-zinc-800/70">
              <li :for={run <- @shown_runs}>
                <.run_row
                  run={run}
                  show_runner
                  padding="-mx-2 px-2 py-3.5"
                  current_account={@current_account}
                />
              </li>
            </ul>
          </:body>
          <:body :if={@current_step == 3 and not @actions_advertised?}>
            <p class="text-sm leading-relaxed text-zinc-400">
              Your runner is connected, but it is not advertising any actions yet. Find the packs
              that match this host, then install one.
            </p>
            <.code_line
              id="onboarding-suggest-packs"
              label="Run on the host"
              value="emisar pack suggest"
              prompt
            />
            <p class="text-sm leading-relaxed text-zinc-400">
              Run one of the <code class="font-mono text-xs text-zinc-300">emisar pack install</code>
              commands it prints. <.doc_link href={~p"/packs"}>Browse the pack catalog</.doc_link>
            </p>
          </:body>
          <:body :if={@current_step == 3 and @actions_advertised?}>
            <p class="text-sm leading-relaxed text-zinc-400">Paste this into your AI agent.</p>
            <.agent_example_prompt id="onboarding-example-prompt" />
            <.connection_status id="setup-run-status" title="Waiting for the first run">
              Runs show up here as they happen.
            </.connection_status>
          </:body>
        </.setup_step>

        <.setup_step
          id="setup-step-team"
          number={4}
          optional
          state={if @team_total > 1, do: :done, else: :upcoming}
          title="Invite your team"
        >
          <:summary :if={@team_total > 1}>{@team_total} members</:summary>
          <:action :if={@team_total > 1}>
            <.step_view_link navigate={~p"/app/#{@current_account}/settings/team"}>
              View
            </.step_view_link>
          </:action>
          <:action :if={@team_total <= 1 and @can_invite_members?}>
            <.button
              navigate={~p"/app/#{@current_account}/settings/team/invite"}
              variant={:secondary}
              size={:md}
            >
              Send an invite
            </.button>
          </:action>
        </.setup_step>
      </ol>

      <div :if={@finished?} class="mt-6">
        <.button type="button" size={:md} phx-click="dismiss_setup">Go to your dashboard</.button>
      </div>

      <p
        :if={not (@can_install_runners? or @can_issue_agent_key? or @can_invite_members?)}
        class="mt-4 text-xs text-zinc-400"
      >
        Setup needs an operator role or above. Ask an owner or admin to connect the
        first runner and agent.
      </p>
    </section>
    """
  end

  defp step_state(_number, _current_step, true), do: :done
  defp step_state(number, number, false), do: :current
  defp step_state(_number, _current_step, false), do: :upcoming

  defp runners_connected_text(runners, actions) do
    connected = "#{runners} #{if runners == 1, do: "runner", else: "runners"} connected"

    if actions > 0 do
      "#{connected} · #{actions} #{if actions == 1, do: "action", else: "actions"} available."
    else
      "#{connected}."
    end
  end

  # The runner one-liner with its one-sentence answer to "what am I running?"
  # and the single-use-key note — the install page's naked grammar (§8.1).
  attr :id, :string, required: true
  attr :install_command, :any, required: true

  defp runner_install_block(assigns) do
    ~H"""
    <p class="text-sm leading-relaxed text-zinc-400">
      Run this on a Linux or macOS server. It installs a small program that connects out to
      emisar, so you don't open any ports.
    </p>
    <%= case @install_command do %>
      <% command when is_binary(command) -> %>
        <.code_line id={@id} value={command} prompt />
        <.status_note
          icon="identity.credential"
          tone={:amber}
          title="Keep this command private"
          primary
        >
          It contains a single-use key that expires in 24 hours.
        </.status_note>
      <% :insecure_transport -> %>
        <.install_transport_refusal variant={:note} />
      <% :unavailable -> %>
        <.install_command_unavailable variant={:note} />
      <% :mint_failed -> %>
        <.status_note icon="state.warning" tone={:rose} title="Couldn't create the install command">
          Refresh the page to try again.
        </.status_note>
      <% nil -> %>
        <div class="flex items-center gap-3 text-sm text-zinc-400">
          <.icon name="state.loading" class="h-4 w-4 animate-spin" /> Generating your install command…
        </div>
    <% end %>
    """
  end

  # The MCP bridge installer — the same command the AI agents page leads with.
  # It finds the AI apps on that computer and connects them after a browser
  # approval, so the dashboard mints no key and shows no secret.
  attr :base_url, :string, required: true
  attr :detected_os, :atom, required: true

  defp agent_install_block(assigns) do
    ~H"""
    <p class="text-sm leading-relaxed text-zinc-400">
      Run this on the computer where you use your AI app, like Claude Code, Cursor, or Codex.
      It connects the apps it finds after you approve in your browser.
    </p>
    <%= case {URLHelpers.mcp_install_command(@base_url), URLHelpers.mcp_windows_install_command(@base_url)} do %>
      <% {{:ok, command}, {:ok, windows_command}} -> %>
        <.os_code_panel id="setup-mcp-install-command" detected={@detected_os}>
          <:tab os={:linux} label="Linux" code={command} />
          <:tab os={:windows} label="Windows" code={windows_command} />
          <:tab os={:macos} label="macOS" code={command} />
        </.os_code_panel>
      <% {{:error, :insecure_base_url}, _windows} -> %>
        <.install_transport_refusal variant={:note} />
      <% _error -> %>
        <.install_command_unavailable variant={:note} />
    <% end %>
    """
  end

  attr :navigate, :string, required: true
  slot :inner_block, required: true

  defp step_view_link(assigns) do
    ~H"""
    <.link navigate={@navigate} class="group text-xs font-medium text-brand-400 hover:text-brand-300">
      {render_slot(@inner_block)} <.cta_arrow class="ml-0.5 h-3 w-3" />
    </.link>
    """
  end

  # One row of the checklist: marker, title (+ optional tag and a right-hand
  # action), a one-line summary once done, and the in-place body while open.
  attr :id, :string, required: true
  attr :number, :integer, required: true
  attr :state, :atom, required: true, values: [:done, :current, :upcoming]
  attr :title, :string, required: true
  attr :optional, :boolean, default: false
  slot :summary
  slot :action
  slot :body

  defp setup_step(assigns) do
    ~H"""
    <li id={@id} data-state={@state} class="flex gap-4 py-5 sm:gap-5">
      <%!-- Marker: brand check once done; the current step's number reads
           brightest; later steps recede. --%>
      <span
        :if={@state == :done}
        class="grid h-7 w-7 shrink-0 place-items-center rounded-full bg-brand-500/15 text-brand-300 ring-1 ring-brand-500/30"
      >
        <.icon name="state.included" class="h-4 w-4" />
      </span>
      <span
        :if={@state != :done}
        class={[
          "grid h-7 w-7 shrink-0 place-items-center rounded-full text-xs font-semibold ring-1",
          if(@state == :current,
            do: "bg-zinc-800 text-zinc-100 ring-zinc-600",
            else: "text-zinc-400 ring-zinc-800"
          )
        ]}
      >
        {@number}
      </span>

      <div class="min-w-0 flex-1">
        <div class="flex min-h-7 flex-wrap items-center gap-x-2 gap-y-1">
          <span class={[
            "font-medium",
            case @state do
              :done -> "text-zinc-400"
              :current -> "text-zinc-100"
              :upcoming -> "text-zinc-300"
            end
          ]}>
            {@title}
          </span>
          <span :if={@optional} class="text-[11px] text-zinc-400">optional</span>
          <div :if={@action != []} class="ml-auto shrink-0 pl-4">{render_slot(@action)}</div>
        </div>
        <p :if={@summary != []} class="mt-0.5 max-w-prose text-sm leading-relaxed text-zinc-400">
          {render_slot(@summary)}
        </p>
        <div :if={@body != []} class="mt-4 max-w-2xl space-y-5">{render_slot(@body)}</div>
      </div>
    </li>
    """
  end

  attr :connected, :integer, required: true
  attr :offline, :integer, required: true
  attr :total, :integer, required: true
  attr :read_failed?, :boolean, required: true
  attr :has_runner_access?, :boolean, required: true
  attr :has_full_runner_access?, :boolean, required: true
  attr :current_account, :map, required: true

  # A failed fleet read leaves the counts at 0, which would pitch "Put your
  # first host online" at an account whose hosts are running — say the read
  # failed instead, in the Team pillar's grammar.
  defp runners_pillar(%{read_failed?: true} = assigns) do
    ~H"""
    <.pillar
      label="Runners"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/runners"}
    >
      <:value>—</:value>
      <:status>Couldn't load your fleet</:status>
    </.pillar>
    """
  end

  defp runners_pillar(%{has_runner_access?: false} = assigns) do
    ~H"""
    <.pillar
      label="Runners"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/runners"}
    >
      <:value>—</:value>
      <:status>No runner access</:status>
    </.pillar>
    """
  end

  defp runners_pillar(%{has_full_runner_access?: false, total: 0} = assigns) do
    ~H"""
    <.pillar
      label="Runners"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/runners"}
    >
      <:value>0</:value>
      <:status>No runners you can access</:status>
    </.pillar>
    """
  end

  defp runners_pillar(%{total: 0} = assigns) do
    ~H"""
    <.pillar_cta
      label="Runners"
      title="Put your first host online"
      cta="One curl command"
      navigate={~p"/app/#{@current_account}/runners/install"}
    />
    """
  end

  defp runners_pillar(assigns) do
    ~H"""
    <.pillar
      label="Runners"
      tone={runners_tone(@connected, @total)}
      status_tone={runners_status_tone(@connected, @offline)}
      navigate={~p"/app/#{@current_account}/runners"}
    >
      <:value>
        {@connected}<span class="text-2xl text-zinc-400"> / {@total} connected</span>
      </:value>
      <:status>{runners_status(@connected, @offline, @total)}</:status>
    </.pillar>
    """
  end

  # connected/total are :integer attrs, but Elixir 1.20's type checker won't
  # carry that into the template and flags `<`/`>` there as a struct
  # comparison. Guard clauses use term ordering (no such warning) and read
  # more clearly. A partial outage is an amber nudge, ALL offline a rose hard
  # stop — the posture line IS the whole offline alarm now (no banner). No " →"
  # in the string: the pillar appends the animated <.cta_arrow> for any attention
  # status.
  #
  # Only runners that are really offline count: a pending or disabled runner is
  # not an outage (the Runners page's own predicate).
  defp runners_status(0, offline, _total) when offline > 0, do: "All runners offline"
  defp runners_status(_connected, offline, _total) when offline > 0, do: "#{offline} offline"
  defp runners_status(connected, _offline, connected), do: "All connected"
  defp runners_status(_connected, _offline, _total), do: "None offline"

  # Tiles wear brand (healthy) or neutral — never amber: two amber tiles at
  # once read as an alarm wall and spend amber's attention value. The STATUS
  # LINE carries the amber.
  defp runners_tone(connected, total) when connected < total, do: :neutral
  defp runners_tone(_connected, _total), do: :brand

  # ALL offline is a hard stop — nothing can dispatch — so the posture line goes
  # ROSE, not the amber a partial outage (some runners still up) gets. That rose
  # line IS the dashboard's whole offline alarm; no separate banner stacks on it.
  defp runners_status_tone(0, offline) when offline > 0, do: :rose
  defp runners_status_tone(_connected, offline) when offline > 0, do: :amber
  defp runners_status_tone(_connected, _offline), do: :neutral

  attr :agents, :map, required: true
  attr :current_account, :map, required: true

  defp agents_pillar(%{agents: %{total: 0}} = assigns) do
    ~H"""
    <.pillar_cta
      label="AI agents"
      title="Connect an AI agent"
      cta="Choose your app"
      navigate={~p"/app/#{@current_account}/agents/connect"}
    />
    """
  end

  defp agents_pillar(assigns) do
    ~H"""
    <.pillar
      label="AI agents"
      tone={if @agents.active_today > 0, do: :brand, else: :neutral}
      navigate={~p"/app/#{@current_account}/agents"}
    >
      <%!-- The bare agent count is just entities; recent activity is the
           operational fact, so it leads the metric in the Runners "N / M"
           grammar. Keep the display suffix to one word; the status line carries
           the exact recency. --%>
      <:value>
        {@agents.active_today}<span class="text-2xl text-zinc-400"> / {@agents.total} active</span>
      </:value>
      <:status>
        <%= if @agents.last_call_at do %>
          last call{" "}<.local_time value={@agents.last_call_at} mode={:relative} />
        <% else %>
          No calls yet
        <% end %>
      </:status>
    </.pillar>
    """
  end

  attr :count, :integer, required: true
  attr :current_account, :map, required: true

  defp packs_pending_banner(assigns) do
    ~H"""
    <.callout
      tone={:amber}
      icon="trust.untrusted"
      title={"#{@count} pack version#{if @count == 1, do: "", else: "s"} need#{if @count == 1, do: "s", else: ""} a decision"}
      navigate={~p"/app/#{@current_account}/packs"}
    >
      Dispatch is blocked for these pack versions until an admin reviews the advertised hash or
      resolves the retired version.
      <%!-- The whole callout is the link — this line is its affordance, in the
           pillar CTA grammar (quiet brand + the house arrow), never a bare
           16px text row. --%>
      <:action>
        <span class="flex items-center gap-1 text-[13px] font-medium text-brand-400 transition-colors group-hover:text-brand-300">
          Review packs <.cta_arrow class="h-3.5 w-3.5" />
        </span>
      </:action>
    </.callout>
    """
  end

  # The Team pillar is the team-onboarding nudge, keyed on member count and SSO
  # state: a solo account (just the owner) reports its honest count and pitches
  # inviting the team; once a team exists, it pitches SSO — federated sign-in
  # for everyone; once SSO is LIVE, the forward action is managing the
  # providers, not enabling what's already on. Per-member MFA posture lives on
  # the Team settings roster, where it's actionable, not as a dashboard stat.
  # A viewer who can't manage SSO gets NO action line — the whole tile already
  # navigates to Team, and pitching a verb their role can't perform is a dead
  # CTA (the LLM-agents pillar made the same call).

  attr :team_security, :any, required: true
  attr :sso_enabled?, :boolean, required: true
  attr :can_manage_sso?, :boolean, required: true
  attr :current_account, :map, required: true

  defp team_pillar(%{team_security: :unavailable} = assigns) do
    ~H"""
    <.pillar
      label="Team"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/settings/team"}
    >
      <:value>—</:value>
      <:status>Couldn't load team data</:status>
    </.pillar>
    """
  end

  # Solo (just the owner): the honest member count, with inviting the team as the
  # forward action. SSO is premature until there IS a team to federate, so it
  # waits for the next state.
  defp team_pillar(%{team_security: %{mfa_total: total}} = assigns) when total <= 1 do
    ~H"""
    <.pillar
      label="Team"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/settings/team/invite"}
    >
      <:value>1<span class="text-2xl text-zinc-400"> member</span></:value>
      <:action>Invite team members</:action>
    </.pillar>
    """
  end

  # No forward action this role can perform, so the last line is a plain fact
  # instead: how many people can change the things the console's locks reserve
  # for them. It answers the question every lock tooltip raises ("Only owners
  # and admins can change this.") — hence that line's own wording — and it
  # stays a fact, with no link or arrow to a page this member cannot act on.
  defp team_pillar(%{can_manage_sso?: false} = assigns) do
    ~H"""
    <.pillar
      label="Team"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/settings/team"}
    >
      <:value>{@team_security.mfa_total}<span class="text-2xl text-zinc-400"> members</span></:value>
      <:status>{team_managers_status(@team_security.team_managers)}</:status>
    </.pillar>
    """
  end

  # A real team exists — the valuable next step is federated identity: pitch
  # enabling SSO until a connection is live, then managing the providers
  # (nudging "Enable" at an account already on SSO reads as a bug). The
  # settings page owns the plan gate either way.
  defp team_pillar(%{sso_enabled?: false} = assigns) do
    ~H"""
    <.pillar
      label="Team"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/settings/team"}
    >
      <:value>{@team_security.mfa_total}<span class="text-2xl text-zinc-400"> members</span></:value>
      <:action>Enable SSO</:action>
    </.pillar>
    """
  end

  defp team_pillar(assigns) do
    ~H"""
    <.pillar
      label="Team"
      tone={:neutral}
      navigate={~p"/app/#{@current_account}/settings/team"}
    >
      <:value>{@team_security.mfa_total}<span class="text-2xl text-zinc-400"> members</span></:value>
      <:action>Manage SSO providers</:action>
    </.pillar>
    """
  end

  defp team_managers_status(1), do: "1 owner or admin"
  defp team_managers_status(count), do: "#{count} owners and admins"

  # -- The pillar card shape --------------------------------------------

  attr :label, :string, required: true
  attr :tone, :atom, required: true, values: [:brand, :neutral]
  attr :status_tone, :atom, default: :neutral, values: [:amber, :rose, :neutral]
  attr :navigate, :string, required: true
  slot :value, required: true
  # A live pillar carries EITHER a posture line (`:status` — dot + fact, tinted
  # by status_tone) OR a forward action (`:action` — a quiet brand link with the
  # house arrow). Runners/LLM report posture; Team nudges an action.
  slot :status
  slot :action

  defp pillar(assigns) do
    ~H"""
    <%!-- A LIVE pillar is naked typography on the canvas — no box. The number
         is the design: label row, a big display figure, a one-line posture.
         Containment is reserved for the CTA state (an invitation earns a box);
         a healthy stat doesn't. --%>
    <%!-- The WHOLE group is one link, and its hover is the house wash
         (bg-white/[0.04]) and NOTHING else — identical to a table row. No
         brand tint on the figure: emerald is the SEMANTIC accent (pass /
         healthy), not a hover decoration for a neutral stat, and the table
         never tints content on hover either. -m/p keeps the resting layout
         identical while the wash breathes past the text. No create link up
         here — the band is pure posture; the pillar's page owns the real
         Add/Connect/Invite action. --%>
    <.link
      navigate={@navigate}
      class="group -m-3 flex flex-col rounded-lg p-3 transition hover:bg-white/[0.04]"
    >
      <span class="truncate text-sm font-medium text-zinc-400">
        {@label}
      </span>
      <div class="mt-3 font-display text-4xl font-semibold leading-none tracking-[-0.03em] text-zinc-50 tabular-nums">
        {render_slot(@value)}
      </div>
      <%!-- The pillar's LAST line sits on one baseline across the whole row —
           bottom-pinned in an equal-height (grid-stretched) column, so the
           agents pillar's extra posture line can't push its forward action a
           row below its siblings'. Here that's the posture line only when no
           action follows it; `pt-` preserves the resting 10px gap once the
           auto margin collapses in the tallest pillar. --%>
      <div
        :if={@status != []}
        class={[
          "flex items-center gap-1.5 text-[13px]",
          if(@action == [], do: "mt-auto pt-2.5", else: "mt-2.5"),
          pillar_status_class(@status_tone)
        ]}
      >
        <.status_dot tone={pillar_dot_tone(@tone, @status_tone)} />
        {render_slot(@status)}
        <%!-- An attention status (amber/rose) is a "go look" — the animated
             arrow (inherits the line's tone) nudges on the pillar hover; a
             healthy/neutral line has nowhere urgent to go, so no arrow. --%>
        <.cta_arrow :if={@status_tone != :neutral} class="h-3.5 w-3.5" />
      </div>
      <%!-- The action line reads as the pillar's affordance — quiet brand,
           the house arrow — since the WHOLE pillar is the link to its target.
           A tile action is a LINK, never a button chip: the button chrome
           reads as a form submit, and the whole tile is already the link. --%>
      <div
        :if={@action != []}
        class="mt-auto flex items-center gap-1 pt-2.5 text-[13px] font-medium text-brand-400 transition-colors group-hover:text-brand-300"
      >
        {render_slot(@action)}
        <.cta_arrow />
      </div>
    </.link>
    """
  end

  # The pillar's overall posture drives the quiet brand dot (healthy only);
  # the STATUS LINE alone carries amber/rose text, so attention tint never
  # stacks into an alarm wall — a healthy pillar stays quiet (no green shout).
  defp pillar_status_class(:amber), do: "text-amber-300"
  defp pillar_status_class(:rose), do: "text-rose-300"
  defp pillar_status_class(:neutral), do: "text-zinc-400"

  # Every posture line leads with its tone dot — attention lines wear their
  # amber/rose, a healthy pillar the quiet brand dot, an idle one neutral.
  defp pillar_dot_tone(_tile, status) when status != :neutral, do: status
  defp pillar_dot_tone(:brand, _status), do: :brand
  defp pillar_dot_tone(_tile, _status), do: :neutral

  attr :label, :string, required: true
  attr :title, :string, required: true
  attr :cta, :string, required: true
  attr :navigate, :string, required: true

  # The pillar's ZERO state — the SAME naked shape as a live stat (label ·
  # headline · sub-line, whole group one link, the house hover wash), so a fresh
  # or half-set-up account reads as the same design, not a card grid grafted
  # onto the naked stats. No box, no icon — emerald lives only on the action
  # line, the one bit of energy a to-do step earns.
  #
  # Each line carries its own payload: the label names the tile, the headline
  # invites the first step, and the action names what the destination page does.
  defp pillar_cta(assigns) do
    ~H"""
    <.link
      navigate={@navigate}
      class="group -m-3 flex flex-col rounded-lg p-3 transition hover:bg-white/[0.04]"
    >
      <span class="truncate text-sm font-medium text-zinc-400">{@label}</span>
      <%!-- The invitation sits in a figure-height (min-h 2.25rem) box, bottom-
           aligned, so its baseline meets the big stat figure's baseline in a
           mixed row; min- (not fixed h-9) lets a wrapped headline grow down on
           narrow columns instead of spilling up into the label. --%>
      <div class="mt-3 flex min-h-[2.25rem] items-end font-display text-xl font-semibold leading-snug tracking-[-0.01em] text-zinc-100">
        {@title}
      </div>
      <%!-- Bottom-pinned like the live pillar's action line, so a mixed row of
           CTA and live pillars still lands every forward action on one baseline. --%>
      <div class="mt-auto flex items-center gap-1 pt-2.5 text-[13px] font-medium text-brand-400 transition-colors group-hover:text-brand-300">
        {@cta}
        <.cta_arrow />
      </div>
    </.link>
    """
  end

  attr :billing, :map, required: true
  attr :current_account, :map, required: true

  defp plan_limit_banner(assigns) do
    headroom = Emisar.Billing.headroom(assigns.billing, :runners)
    assigns = assign(assigns, :headroom, headroom)

    ~H"""
    <%= if @headroom == :at_limit do %>
      <.callout
        tone={:rose}
        icon="state.warning"
        title={"You're at your runner limit (#{@billing.runner_count} of #{@billing.runner_limit})."}
        class="mt-10"
      >
        The next runner that tries to register will get a 402 response and fail to come
        online. Upgrade the plan to add more, or remove an unused runner first.
        <.doc_link href={~p"/docs/limits"}>Plan limits docs</.doc_link>
        <:action>
          <.button
            variant={:secondary}
            size={:sm}
            navigate={~p"/app/#{@current_account}/settings/billing"}
          >
            See plans
          </.button>
        </:action>
      </.callout>
    <% else %>
      <.callout
        tone={:amber}
        icon="state.warning"
        title={"One runner slot left on the #{@billing.plan_name} plan (#{@billing.runner_count} of #{@billing.runner_limit})."}
        class="mt-10"
      >
        Your next install will use the last slot. Upgrade now if you expect to
        add more. <.doc_link href={~p"/docs/limits"}>Plan limits docs</.doc_link>
        <:action>
          <.button
            variant={:secondary}
            size={:sm}
            navigate={~p"/app/#{@current_account}/settings/billing"}
          >
            See plans
          </.button>
        </:action>
      </.callout>
    <% end %>
    """
  end

  defp runner_headroom_warn?(billing) do
    Emisar.Billing.headroom(billing, :runners) in [:warning, :at_limit]
  end
end
