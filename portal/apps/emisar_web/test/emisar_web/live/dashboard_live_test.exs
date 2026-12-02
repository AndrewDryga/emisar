defmodule EmisarWeb.DashboardLiveTest do
  use EmisarWeb.ConnCase, async: true

  describe "GET /app" do
    test "redirects anonymous users to /sign_in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign_in"}}} = live(conn, ~p"/app")
    end

    test "a suspended Member's entry leaves the cookie and /app goes to sign-in", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      token = session_token(conn, account)
      Fixtures.Memberships.suspend_membership(owner)

      # The only entry no longer authenticates, so the slugless page prunes it
      # (its row is deleted) and sends the browser to the sign-in picker.
      conn = get(conn, ~p"/app")

      assert redirected_to(conn) == ~p"/sign_in"
      assert get_session(conn, :sessions) == nil
      assert Emisar.Auth.fetch_session_by_token(token, account.id) == {:error, :not_found}
    end

    test "an operator lands on the dashboard, not billing", %{conn: conn} do
      {_owner_conn, _owner, account} = register_and_log_in(conn)

      operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      # An operator can read runs, so the dashboard is theirs — the first-run
      # checklist (a fresh account has no runs), not a bounce to billing.
      {:ok, lv, html} =
        build_conn()
        |> log_in_member(operator)
        |> live(~p"/app/#{account}")

      assert html =~ "Get emisar working"
      assert has_element?(lv, "a[href='#{~p"/app/#{account}"}']", "Dashboard")
    end

    test "the shell's mobile drawer is a focus-contained dialog wired to its trigger",
         %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      # The hamburger announces what it controls and whether it's open; the
      # open/close JS commands keep aria-expanded accurate.
      [hamburger] = Regex.run(~r/<button[^>]*id="mobile-nav-open"[^>]*>/, html)
      assert hamburger =~ ~s(aria-controls="mobile-nav")
      assert hamburger =~ ~s(aria-expanded="false")

      # The drawer is a labelled modal dialog; focus_wrap contains Tab inside
      # it and DialogFocus returns focus to the hamburger on close (behavior
      # verified in the browser — the suite has no DOM).
      [drawer] = Regex.run(~r/<div[^>]*id="mobile-nav"[^>]*>/, html)
      assert drawer =~ ~s(role="dialog")
      assert drawer =~ ~s(aria-modal="true")
      assert drawer =~ ~s(phx-hook="DialogFocus")
      assert html =~ ~s(id="mobile-nav-wrap")
      assert html =~ ~s(phx-hook="Phoenix.FocusWrap")
    end

    test "a fresh account opens on step 1 with the runner install command in place",
         %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      # Install commands need HTTPS except on localhost, like a dev portal.
      conn = %{conn | host: "localhost", port: 4000}

      # The dead render mints nothing: a plain GET, a prefetch, or a bot never
      # holds an enrollment key.
      conn |> get(~p"/app/#{account}") |> html_response(200)
      assert Emisar.Repo.all(Emisar.Runners.EnrollmentKey) == []

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      # An ORDERED path to the first run, with the open step doing its work in
      # place and later steps showing only their titles.
      assert html =~ "Get emisar working"
      assert html =~ "without SSH keys"
      assert html =~ "Connect a runner"
      assert html =~ "Connect your AI agent"
      assert html =~ "Run your first check"
      assert html =~ "Invite your team"
      assert html =~ "optional"

      assert has_element?(
               lv,
               "#setup-runner-install-command",
               "EMISAR_ENROLLMENT_KEY=emkey-enroll-"
             )

      assert html =~ "Keep this command private"
      assert html =~ "Waiting for your runner"
      refute has_element?(lv, "#setup-mcp-install-command-linux")
      refute html =~ "load, memory, disk, and any failed services"
      # The operational sections wait until setup resolves.
      refute html =~ "Recent runs"

      # One key per live socket: a refresh re-reads the fleet but never mints again.
      assert [_key] = Emisar.Repo.all(Emisar.Runners.EnrollmentKey)
      send(lv.pid, :refresh_dashboard)
      render(lv)
      assert [_key] = Emisar.Repo.all(Emisar.Runners.EnrollmentKey)
    end

    test "the install command's grace period turns the wait line into what to check",
         %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      # Install commands need HTTPS except on localhost, like a dev portal.
      conn = %{conn | host: "localhost", port: 4000}
      {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

      refute render(lv) =~ "Still waiting for your runner"

      # The timer the mint armed; sent directly so the test skips the wait.
      send(lv.pid, :reveal_troubleshooting)

      html = render(lv)
      assert html =~ "Still waiting for your runner"
      assert html =~ "sudo emisar doctor"
    end

    test "a runner alone keeps the checklist — step 1 done, agent step current", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      # Install commands need HTTPS except on localhost, like a dev portal.
      conn = %{conn | host: "localhost", port: 4000}
      Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "Get emisar working"
      assert html =~ "1 of 3 done"
      assert html =~ "1 runner connected"
      # Step 2 is open: the same bridge installer the AI agents page leads with,
      # plus the way to the other connection methods. It mints no agent key.
      assert has_element?(lv, "#setup-mcp-install-command-linux", "install-mcp.sh")
      assert html =~ "Waiting for your agent"

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/agents/connect"}']",
               "See all ways to connect"
             )

      assert Emisar.Repo.all(Emisar.ApiKeys.ApiKey) == []
      # A connected runner needs no install command.
      assert Emisar.Repo.all(Emisar.Runners.EnrollmentKey) == []
      refute html =~ "Recent runs"
    end

    test "an installed but offline runner keeps step 1 open with recovery in place",
         %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      # Install commands need HTTPS except on localhost, like a dev portal.
      conn = %{conn | host: "localhost", port: 4000}

      runner =
        Fixtures.Runners.create_runner(account_id: account.id, name: "edge-07", connected?: false)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      # A stored runner row is not a connected runner: the step stays open,
      # names the host, and says how to bring it back.
      refute html =~ "1 of 3 done"
      refute html =~ "1 runner connected"
      assert html =~ "Bring a runner online"
      assert has_element?(lv, "a[href='#{~p"/app/#{account}/runners/#{runner.id}"}']", "edge-07")
      assert html =~ "sudo emisar doctor"
      assert html =~ "launchd on macOS"
      assert html =~ "Waiting for a runner to connect"

      # A fresh host is one click away, and only that click mints its key.
      assert Emisar.Repo.all(Emisar.Runners.EnrollmentKey) == []
      lv |> element("#setup-new-host summary") |> render_click()

      assert has_element?(
               lv,
               "#setup-new-host-install-command",
               "EMISAR_ENROLLMENT_KEY=emkey-enroll-"
             )

      assert [_key] = Emisar.Repo.all(Emisar.Runners.EnrollmentKey)
    end

    test "a runner last seen an hour ago reads offline, not connected", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      runner = Fixtures.Runners.create_runner(account_id: account.id, connected?: false)
      Fixtures.Runners.mark_disconnected_at(runner, DateTime.add(DateTime.utc_now(), -3600))

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      # A host that connected once and dropped an hour ago is stale state, not
      # a completed step — only live presence completes "Connect a runner".
      refute html =~ "1 runner connected"
      assert html =~ "Bring a runner online"
    end

    test "an issued key that never authenticated keeps the agent step incomplete",
         %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      Fixtures.Runners.create_runner(account_id: account.id)

      {_raw, _key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: owner.id
        )

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      # Minting a key proves nothing about the agent side: completion waits for
      # an observed authenticated MCP call, and the copy says what's missing.
      assert html =~ "1 of 3 done"
      refute html =~ "1 agent connected"
      assert html =~ "Waiting for your agent"
    end

    test "an authenticated agent call completes step 2 and activates the first-action step",
         %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      runner = Fixtures.Runners.create_runner(account_id: account.id)
      Fixtures.Catalog.create_action(runner: runner)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: owner.id
        )

      Fixtures.ApiKeys.mark_used(key)

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      # An online action-bearing runner + a credential an agent has actually
      # used: both connections read done and the first-run prompt is usable.
      assert html =~ "2 of 3 done"
      assert html =~ "1 agent connected"
      assert html =~ "Run your first check"
      assert html =~ "Paste this into your AI agent."
      assert html =~ "load, memory, disk, and any failed services"
      assert html =~ "Waiting for the first run"
      refute html =~ "Install a pack from the catalog"
    end

    test "an agent connecting while the dashboard is open completes the agent step", %{
      conn: conn
    } do
      {conn, owner, account} = register_and_log_in(conn)
      runner = Fixtures.Runners.create_runner(account_id: account.id)
      Fixtures.Catalog.create_action(runner: runner)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "1 of 3 done"

      # The key's own broadcast queues the refresh; the test only skips the
      # debounce wait.
      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: owner.id
        )

      Fixtures.ApiKeys.mark_used(key)
      send(lv.pid, :refresh_dashboard)

      html = render(lv)
      assert html =~ "2 of 3 done"
      assert html =~ "1 agent connected"
    end

    test "actions advertised only by an offline runner don't count as ready", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      Fixtures.Runners.create_runner(account_id: account.id)
      offline_runner = Fixtures.Runners.create_runner(account_id: account.id, connected?: false)
      Fixtures.Catalog.create_action(runner: offline_runner)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: owner.id
        )

      Fixtures.ApiKeys.mark_used(key)

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      # The offline runner's leftover catalog rows can't back a dispatch — the
      # checklist asks for a pack on the runner that is actually online.
      assert html =~ "Install a pack from the catalog"
      refute html =~ "load, memory, disk, and any failed services"
    end

    test "a viewer sees truthful setup state but no setup actions", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      Fixtures.Memberships.force_role(owner, "viewer")

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      # A viewer can read every checklist fact, so the state is truthful — but
      # every setup action is gated to roles that can actually perform it.
      assert html =~ "Get emisar working"
      assert html =~ "Setup needs an operator role or above"
      # Truthful state, but no install command — and no key minted for it.
      assert html =~ "Waiting for your runner"
      refute html =~ "emkey-enroll-"
      refute html =~ "Set up now"
      assert Emisar.Repo.all(Emisar.Runners.EnrollmentKey) == []
    end

    test "a member with no runner access sees the operational dashboard, not runner onboarding",
         %{conn: conn} do
      {_owner_conn, _owner, account} = register_and_log_in(conn)

      member =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator",
          runner_access_mode: "none"
        )

      {:ok, lv, html} =
        build_conn()
        |> log_in_member(member)
        |> live(~p"/app/#{account}")

      refute html =~ "Get emisar working"
      refute html =~ "Connect a runner"
      refute html =~ ~p"/app/#{account}/runners/install"
      assert html =~ "No runner access"
      assert html =~ "Recent runs"
      assert html =~ "No recent runs."
      assert has_element?(lv, "a[href='#{~p"/app/#{account}/runners"}']", "No runner access")
    end

    test "an empty restricted scope does not masquerade as an empty account", %{conn: conn} do
      {_owner_conn, _owner, account} = register_and_log_in(conn)

      member = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      {:ok, restricted} = Emisar.Accounts.RunnerAccess.restricted(["production"], [])
      Fixtures.Memberships.force_runner_access(member, restricted)

      {:ok, _lv, html} =
        build_conn()
        |> log_in_member(member)
        |> live(~p"/app/#{account}")

      refute html =~ "Get emisar working"
      refute html =~ "Put your first host online"
      assert html =~ "No runners you can access"
      assert html =~ "Recent runs"
    end

    test "renders the operational dashboard once a run exists", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)

      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, _raw, _key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      # The checklist owns the whole path to the first run; a landed run hands off.
      first_run(account, runner)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      refute html =~ "Get emisar working"
      # The runners pillar carries live state (one registered runner,
      # not connected in a test) and the runs section returns.
      assert html =~ "/ 1 connected"
      assert html =~ "/ 1 active"
      refute html =~ "active today"
      assert html =~ "Recent runs"

      # A solo account (just the owner) reports its honest member count and
      # nudges an invite — never the premature "Enable SSO"
      # SSO pitch, which waits for a team to exist.
      assert html =~ "1<span class=\"text-2xl text-zinc-400\"> member</span>"

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/settings/team/invite"}']",
               "Invite team members"
             )

      refute html =~ "Enable SSO"
    end

    test "the agents pillar counts a live key behind twenty newer dead ones", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")
      now = DateTime.utc_now()

      {:ok, _raw, live_key} = Emisar.ApiKeys.create_key(%{name: "Live bot"}, subject)

      live_key
      |> Ecto.Changeset.change(last_used_at: DateTime.add(now, -60, :second))
      |> Emisar.Repo.update!()

      for n <- 1..20 do
        {:ok, _raw, key} = Emisar.ApiKeys.create_key(%{name: "Old bot #{n}"}, subject)
        key |> Ecto.Changeset.change(revoked_at: now) |> Emisar.Repo.update!()
      end

      first_run(account, runner)
      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "1<span class=\"text-2xl text-zinc-400\"> / 1 active</span>"
    end

    test "describes pending approvals as shared review work", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, run} =
        Emisar.Runs.create_run(%{
          account_id: account.id,
          initiating_membership_id: owner.id,
          runner_id: runner.id,
          action_id: "linux.uptime",
          args: %{},
          reason: "dashboard copy test",
          source: "operator"
        })

      {:ok, _request} = Emisar.Approvals.create_request(run, "confirm the change")

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "Awaiting review"
      assert html =~ "1 pending decision"
      refute html =~ "waiting on you"
      refute html =~ "your approval"
    end

    test "a held runbook execution names its runbook, never a bare dash", %{conn: conn} do
      # A runbook_execution request carries no action_id, so reading one straight
      # off the context printed "—" as the row's whole identity — the operator
      # could not tell which of several held executions the row was.
      {conn, owner, account} = register_and_log_in(conn)

      request =
        Fixtures.Approvals.create_execution_request(account, owner, %{
          runbook_title: "Rotate the edge certificates"
        })

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "Awaiting review"

      href = ~p"/app/#{account}/approvals/#{request.id}"
      row = lv |> element(~s(a[href="#{href}"])) |> render()

      assert row =~ "Rotate the edge certificates"
      refute row =~ "—"
    end

    test "the Team pillar pitches SSO once a real team exists", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)

      # A landed run puts the account on the operational dashboard (not the
      # checklist), so its pillars render.
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, _raw, _key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      first_run(account, runner)

      # A second member turns "solo" into a team.

      Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "2<span class=\"text-2xl text-zinc-400\"> members</span>"
      assert html =~ "Enable SSO"

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/settings/team"}']",
               "Enable SSO"
             )

      refute html =~ "Invite team members"
    end

    test "the Team pillar follows a member removed while the dashboard is open", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, _raw, _key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      first_run(account, runner)
      operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "2<span class=\"text-2xl text-zinc-400\"> members</span>"

      {:ok, _removed} = Emisar.Accounts.delete_membership(operator, subject)
      # The team broadcast only schedules the refresh; fire the debounce message.
      send(lv.pid, :refresh_dashboard)

      html = render(lv)
      assert html =~ "1<span class=\"text-2xl text-zinc-400\"> member</span>"

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/settings/team/invite"}']",
               "Invite team members"
             )
    end

    test "the Team pillar flips to managing providers once SSO is live", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)

      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, _raw, _key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      first_run(account, runner)

      Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      Fixtures.SSO.create_identity_provider(account_id: account.id, enabled: true)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      # Nudging "Enable" at an account already on SSO reads as a bug — the
      # forward action is managing the providers, same destination.
      refute html =~ "Enable SSO"

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/settings/team"}']",
               "Manage SSO providers"
             )
    end

    test "an operator's Team pillar reports the count and offers no SSO verb", %{conn: conn} do
      {_owner_conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)

      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")

      {:ok, _raw, _key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      first_run(account, runner)

      operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      Fixtures.SSO.create_identity_provider(account_id: account.id, enabled: true)

      {:ok, _lv, html} =
        build_conn() |> log_in_member(operator) |> live(~p"/app/#{account}")

      # The tile still reports where the team stands and still navigates to
      # Team; what it must not do is pitch a verb this role cannot perform.
      assert html =~ "2<span class=\"text-2xl text-zinc-400\"> members</span>"
      refute html =~ "Manage SSO providers"
      refute html =~ "Enable SSO"

      # With no verb to offer, the last line is a plain fact instead — the
      # answer to the question every lock tooltip on the console raises.
      assert html =~ "1 owner or admin"
    end

    test "the operator's Team pillar counts every owner and admin", %{conn: conn} do
      {_owner_conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "runner-1")
      {:ok, _raw, _key} = Emisar.ApiKeys.create_key(%{name: "Bot"}, subject)
      first_run(account, runner)

      Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
      # The finance seat manages no team, so it is a member and not a manager.
      Fixtures.Memberships.create_membership(account_id: account.id, role: "billing_manager")

      operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      {:ok, _lv, html} =
        build_conn() |> log_in_member(operator) |> live(~p"/app/#{account}")

      assert html =~ "4<span class=\"text-2xl text-zinc-400\"> members</span>"
      assert html =~ "2 owners and admins"
    end

    test "both connected but no advertised actions: the checklist requires a catalog pack first",
         %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)
      runner = Fixtures.Runners.create_runner(account_id: account.id)

      {:ok, _raw, key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      Fixtures.ApiKeys.mark_used(key)

      # Both connections exist, but the runner cannot execute anything yet. The
      # checklist replaces the unusable prompt with the missing setup action.
      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "Get emisar working"
      assert html =~ "Install a pack from the catalog"
      assert html =~ "not advertising any actions yet"
      assert html =~ "emisar pack suggest"
      assert html =~ "emisar pack install"
      refute html =~ "load, memory, disk, and any failed services"

      assert has_element?(
               lv,
               "a[href='#{~p"/packs"}']",
               "Browse the pack catalog"
             )

      # Once the runner advertises an action, the first-run prompt becomes
      # truthful and usable without requiring a page refresh.
      Fixtures.Catalog.create_action(runner: runner)

      send(lv.pid, %{
        event: "presence_diff",
        payload: %{joins: %{runner.id => %{metas: [%{}]}}, leaves: %{}}
      })

      send(lv.pid, :refresh_dashboard)
      html = render(lv)
      assert html =~ "Run your first check"
      assert html =~ "load, memory, disk, and any failed services"
      refute html =~ "Install a pack from the catalog"
      refute html =~ "emisar pack suggest"

      # The first run hands off to the pillars — the checklist is gone.
      first_run(account, runner)
      {:ok, _lv2, html2} = live(conn, ~p"/app/#{account}")
      refute html2 =~ "Get emisar working"
      assert html2 =~ "Recent runs"
    end

    test "a pack installed over an open runner connection completes the pack step", %{
      conn: conn
    } do
      {conn, owner, account} = register_and_log_in(conn)
      subject = Fixtures.Subjects.subject_for(owner)
      runner = Fixtures.Runners.create_runner(account_id: account.id)

      {:ok, _raw, key} =
        Emisar.ApiKeys.create_key(
          %{name: "Bot", scopes: ["actions:read"], runner_filter: []},
          subject
        )

      Fixtures.ApiKeys.mark_used(key)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "Install a pack from the catalog"

      # The re-advertise moves no presence; only the catalog signal arrives.
      Fixtures.Catalog.create_action(runner: runner)
      send(lv.pid, {:catalog_changed, account.id})
      send(lv.pid, :refresh_dashboard)

      html = render(lv)
      assert html =~ "Run your first check"
      refute html =~ "Install a pack from the catalog"
    end

    # every sub-read on the dashboard flows through
    # `current_subject`, so the board is account-scoped: A's operator sees A's
    # recent run + pending approval and never B's, even though both accounts have
    # both. (The foreign-slug 404 lives in account_slug_authz_test; this is the
    # in-account data scoping of the dashboard's own reads.)
    test "cross-account — the dashboard shows only this account's data", %{conn: conn} do
      {conn, owner_a, account_a} = register_and_log_in(conn)
      runner_a = Fixtures.Runners.create_runner(account_id: account_a.id)

      {:ok, run_a} =
        Emisar.Runs.create_run(%{
          account_id: account_a.id,
          initiating_membership_id: owner_a.id,
          runner_id: runner_a.id,
          action_id: "linux.alpha_dash",
          args: %{},
          reason: "a's run",
          source: "operator"
        })

      {:ok, _request_a} = Emisar.Approvals.create_request(run_a, "needs sign-off")

      # Account B (a different owner) has its own runner, run, and approval.
      {owner_b, account_b, _subject_b} = Fixtures.Subjects.owner_subject()
      runner_b = Fixtures.Runners.create_runner(account_id: account_b.id)

      {:ok, run_b} =
        Emisar.Runs.create_run(%{
          account_id: account_b.id,
          initiating_membership_id: owner_b.id,
          runner_id: runner_b.id,
          action_id: "linux.bravo_dash",
          args: %{},
          reason: "b's run",
          source: "operator"
        })

      {:ok, _request_b} = Emisar.Approvals.create_request(run_b, "b's sign-off")

      {:ok, _lv, html} = live(conn, ~p"/app/#{account_a}")

      # A's run (recent-runs row) + A's pending approval (the lead panel) show…
      # (segment match: run_row renders the id through dotted_mono, which puts
      # a <wbr> after each dot, so the full dotted string never appears verbatim)
      assert html =~ "alpha_dash"
      # …and nothing from B leaks onto A's board.
      refute html =~ "bravo_dash"
    end

    # The checklist's links go to real routes; its buttons only reveal setup in
    # place. Opening the agent step early shows the bridge installer, which
    # mints nothing on the dashboard.
    test "the agent step opens early in place and links to the other ways to connect",
         %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      # Install commands need HTTPS except on localhost, like a dev portal.
      conn = %{conn | host: "localhost", port: 4000}

      {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/settings/team/invite"}']",
               "Send an invite"
             )

      refute has_element?(lv, "#setup-mcp-install-command-linux")
      lv |> element("button", "Set up now") |> render_click()

      assert has_element?(lv, "#setup-mcp-install-command-linux", "install-mcp.sh")

      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/agents/connect"}']",
               "See all ways to connect"
             )

      assert Emisar.Repo.all(Emisar.ApiKeys.ApiKey) == []

      lv |> element("button", "Hide") |> render_click()
      refute has_element?(lv, "#setup-mcp-install-command-linux")
    end

    test "a first run landing while the dashboard is open shows it, then hands off",
         %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      runner = Fixtures.Runners.create_runner(account_id: account.id, name: "web-9")
      Fixtures.Catalog.create_action(runner: runner)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: owner.id
        )

      Fixtures.ApiKeys.mark_used(key)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "2 of 3 done"

      # The run's own broadcast queues the refresh; the test skips the debounce.
      first_run(account, runner)
      send(lv.pid, :refresh_dashboard)

      # Step 3 lists the run as the shared run row; the pillars wait.
      html = render(lv)
      assert has_element?(lv, "#setup-checklist h2", "You're set up")
      assert html =~ "3 of 3 done"
      assert html =~ "Your first runs are in."
      assert html =~ "uptime"
      assert html =~ "on web-9"
      refute html =~ "Recent runs"

      lv |> element("button", "Go to your dashboard") |> render_click()

      refute has_element?(lv, "#setup-checklist")
      assert render(lv) =~ "Recent runs"
    end

    test "the empty agent pillar opens the app selector directly", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      Fixtures.Runs.create_run(account_id: account.id)

      {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

      assert has_element?(lv, "a[href='/app/#{account.slug}/agents/connect']", "Choose your app")
      refute has_element?(lv, "a[href='/app/#{account.slug}/agents']", "Choose your app")
    end

    test "runner topology broadcasts schedule a debounced fleet refresh", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "Get emisar working"

      # A runner registers elsewhere; the dashboard hears the topology-changing
      # Presence diff and arms a debounced runner-only refresh. Inject the timer
      # directly so the checklist flips without waiting in the test.
      runner = Fixtures.Runners.create_runner(account_id: account.id)

      send(lv.pid, %{
        event: "presence_diff",
        payload: %{joins: %{runner.id => %{metas: [%{}]}}, leaves: %{}}
      })

      send(lv.pid, :refresh_dashboard)
      assert render(lv) =~ "1 of 3 done"

      # Unrelated message shapes are ignored, never a crash.
      send(lv.pid, :stray_message)
      assert render(lv) =~ "1 of 3 done"
    end

    test "deleting an offline runner recounts the fleet pillar without a presence change", %{
      conn: conn
    } do
      {conn, owner, account} = register_and_log_in(conn)
      kept = Fixtures.Runners.create_runner(account_id: account.id, connected?: false)
      removed = Fixtures.Runners.create_runner(account_id: account.id, connected?: false)
      first_run(account, kept)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "/ 2 connected"

      # The lifecycle broadcast queues the refresh; the test only skips the
      # debounce wait.
      {:ok, _deleted} =
        Emisar.Runners.delete_runner(removed, Fixtures.Subjects.subject_for(owner))

      send(lv.pid, :refresh_dashboard)

      assert render(lv) =~ "/ 1 connected"
    end

    test "a run event refreshes only the recent runs it renders", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

      # The header digest is DERIVED from the rows just read (so it can only ever
      # describe them — §7.36), which also costs no second windowed read.
      # One current identity check plus the shared run read; no scope query.
      assert refresh_query_count(lv, {:run_updated, Ecto.UUID.generate()}) == 2
    end

    test "an approval event refreshes only the fixed five-row queue snippet", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)
      {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

      # Current identity, two current action-access reads, and the bounded list.
      assert refresh_query_count(lv, {:approval_updated, Ecto.UUID.generate()}) == 4
    end

    test "a runner topology event refreshes only fleet and advertised-action facts", %{
      conn: conn
    } do
      {conn, _owner, account} = register_and_log_in(conn)
      {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

      event = %{
        event: "presence_diff",
        payload: %{joins: %{Ecto.UUID.generate() => %{metas: [%{}]}}, leaves: %{}}
      }

      # Current identity + shared runner inventory + Catalog's current grant
      # gate. Empty action candidates skip catalog rows, never authorization.
      assert refresh_query_count(lv, event) == 3
    end

    test "past the first run a topology event reads no row per runner or advertised action", %{
      conn: conn
    } do
      # `actions_advertised?` has ONE consumer, the setup checklist, which cannot
      # render once a run exists — so past the first run neither the whole scoped
      # fleet nor the (runner x advertised action) catalog is read, and the two
      # integers the pillar renders are counted in the database instead. The
      # tell is that the refresh reads the SAME number of rows whatever the
      # fleet's size; before, it grew with runners x actions.
      small = fleet_refresh_rows(conn, 1)
      large = fleet_refresh_rows(conn, 4)

      assert small == large
    end
  end

  describe "same-role runner scope change" do
    test "an open dashboard re-derives runner-dependent flags", %{conn: conn} do
      {_owner_conn, _owner, account} = register_and_log_in(conn)
      {:ok, none} = Emisar.Accounts.RunnerAccess.restricted(["nowhere"], [])

      membership =
        Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
        |> Fixtures.Memberships.force_runner_access(none)

      {:ok, lv, _html} = live(log_in_member(build_conn(), membership), ~p"/app/#{account}")
      refute :sys.get_state(lv.pid).socket.assigns.has_full_runner_access?

      Fixtures.Memberships.force_runner_access(membership, Emisar.Accounts.RunnerAccess.all())
      send(lv.pid, {:list_changed, :team, "membership.runner_access_changed", membership.id})
      render(lv)

      assigns = :sys.get_state(lv.pid).socket.assigns
      assert assigns.has_full_runner_access?
      assert assigns.can_install_runners?
    end
  end

  describe "billing-status banner" do
    setup %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      %{conn: conn, user: owner, account: account}
    end

    test "a past_due subscription surfaces the alert + a manage-billing link for an owner",
         %{conn: conn, account: account} do
      Fixtures.Accounts.create_subscription(account, "team",
        status: "past_due",
        collection_mode: "automatic"
      )

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "Payment overdue"
      # The owner can act — the banner links to the billing page (manage there).
      assert has_element?(
               lv,
               "a[href='#{~p"/app/#{account}/settings/billing"}']",
               "Manage billing"
             )
    end

    test "a healthy account shows no billing banner", %{conn: conn, account: account} do
      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      refute html =~ "Payment overdue"
      refute html =~ "Subscription ended"
    end

    test "a viewer sees the alert but not the manage action (it's owner-gated)", %{
      conn: conn,
      user: user,
      account: account
    } do
      Fixtures.Accounts.create_subscription(account, "team",
        status: "past_due",
        collection_mode: "automatic"
      )

      Fixtures.Memberships.force_role(user, "viewer")

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      # Every member should KNOW there's a payment problem…
      assert html =~ "Payment overdue"
      # …but only an owner gets the manage affordance.
      refute has_element?(lv, "a[href='/app/settings/billing']", "Manage billing")
    end
  end

  describe "plan / packs headroom banners" do
    setup %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      %{conn: conn, owner: owner, account: account}
    end

    # at the plan's runner cap the dashboard renders the
    # rose at-limit banner (the next register would 402). The free plan caps at
    # 3 runners; fill all three.
    test "at the runner limit, the at-limit banner renders", %{conn: conn, account: account} do
      for _ <- 1..3, do: Fixtures.Runners.create_runner(account_id: account.id)

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "You&#39;re at your runner limit (3 of 3)."
    end

    # The stat row is the dashboard's identity, so orientation leads and
    # attention follows it — an alert between the page title and the numbers
    # read as the page's own content.
    test "the attention stack renders below the pillar stat row", %{
      conn: conn,
      account: account
    } do
      [runner | _rest] = for _ <- 1..3, do: Fixtures.Runners.create_runner(account_id: account.id)
      first_run(account, runner)

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      assert [before_banner, _after_banner] = String.split(html, "at your runner limit", parts: 2)
      assert before_banner =~ "/ 3 connected"
    end

    # (the near-limit half) — one slot short of the cap shows
    # the softer amber "one slot left" variant, not the at-limit rose one.
    test "near the runner limit, the amber 'one slot left' banner renders", %{
      conn: conn,
      account: account
    } do
      for _ <- 1..2, do: Fixtures.Runners.create_runner(account_id: account.id)

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "One runner slot left"
      refute html =~ "at your runner limit"
    end

    test "a runner registering while the dashboard is open moves the plan banner too", %{
      conn: conn,
      account: account
    } do
      for _ <- 1..2, do: Fixtures.Runners.create_runner(account_id: account.id)
      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "One runner slot left"

      runner = Fixtures.Runners.create_runner(account_id: account.id)

      send(lv.pid, %{
        event: "presence_diff",
        payload: %{joins: %{runner.id => %{metas: [%{}]}}, leaves: %{}}
      })

      send(lv.pid, :refresh_dashboard)

      html = render(lv)
      assert html =~ "You&#39;re at your runner limit (3 of 3)."
      refute html =~ "One runner slot left"
    end

    test "a disabled runner is not counted as offline in the runners pillar", %{
      conn: conn,
      account: account
    } do
      connected = Fixtures.Runners.create_runner(account_id: account.id)
      first_run(account, connected)

      Fixtures.Runners.create_runner(account_id: account.id, connected?: false)
      |> Fixtures.Runners.disable_runner()

      {:ok, _lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "None offline"
      refute html =~ "1 offline"
      refute html =~ "All runners offline"
    end

    test "disabling an offline runner frees its plan slot on the open dashboard", %{
      conn: conn,
      owner: owner,
      account: account
    } do
      [runner | _rest] =
        for _ <- 1..3,
            do: Fixtures.Runners.create_runner(account_id: account.id, connected?: false)

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")
      assert html =~ "You&#39;re at your runner limit (3 of 3)."

      # Disabling moves neither presence nor the fleet total, only the plan
      # count; the lifecycle broadcast queues the refresh.
      {:ok, _disabled} =
        Emisar.Runners.disable_runner(runner, Fixtures.Subjects.subject_for(owner))

      send(lv.pid, :refresh_dashboard)

      html = render(lv)
      assert html =~ "One runner slot left"
      refute html =~ "at your runner limit"
    end

    # when a runner advertises a pack version no operator has trusted yet
    # (`count_pack_versions_needing_decision > 0`), the dashboard surfaces the
    # amber packs-decision banner linking to the Packs page (dispatch is
    # blocked against those packs until an admin resolves the decision).
    test "a pending pack version surfaces the packs-pending-trust banner", %{
      conn: conn,
      account: account
    } do
      runner = Fixtures.Runners.create_runner(account_id: account.id)

      # A custom (no-baseline) pack advertises an action and lands :pending — the
      # runner reports a hash no operator has trusted.
      {:ok, _} =
        Emisar.Catalog.observe_state(runner, %{
          "hostname" => "h",
          "version" => "0.1",
          "labels" => %{},
          "packs" => %{
            "custom" => %{
              "version" => "1.0",
              "hash" => Fixtures.Catalog.pack_hash("PENDING")
            }
          },
          "actions" => [
            %{
              "id" => "custom.do",
              "pack_id" => "custom",
              "title" => "Do",
              "kind" => "exec",
              "risk" => "low",
              "args" => []
            }
          ]
        })

      {:ok, lv, html} = live(conn, ~p"/app/#{account}")

      assert html =~ "need"
      assert html =~ "a decision"
      # …and it links to the Packs page where the admin resolves it.
      assert has_element?(lv, "a[href='#{~p"/app/#{account}/packs"}']")
    end
  end

  describe "a billing_manager's console" do
    test "redirects to billing, where the nav offers only what the role can open", %{conn: conn} do
      {_owner_conn, _owner, account} = register_and_log_in(conn)

      member =
        Fixtures.Memberships.create_membership(account_id: account.id, role: "billing_manager")

      conn = log_in_member(Phoenix.ConnTest.build_conn(), member)

      # The dashboard is runner onboarding + dispatch a finance-only seat can't
      # perform (every tile reads :unauthorized), so /app bounces to billing —
      # the seat's actual job — instead of a dead-end first-run checklist.
      billing = ~p"/app/#{account}/settings/billing"
      assert {:error, {:live_redirect, %{to: ^billing}}} = live(conn, ~p"/app/#{account}")

      # And on billing the nav still offers only what the role can open.
      {:ok, lv, _html} = live(conn, billing)

      # The seat's three surfaces: Billing is its job, the roster is every
      # member's floor, and Audit opens onto the billing slice of the trail
      # (`Audit.Authorizer.for_subject/2` withholds the rest of the rows).
      assert has_element?(lv, "a[href='#{~p"/app/#{account}/settings/billing"}']")
      assert has_element?(lv, "a[href='#{~p"/app/#{account}/settings/team"}']")
      assert has_element?(lv, "a[href='#{~p"/app/#{account}/audit"}']")

      # The sections the role holds no view permission for are gone.
      refute has_element?(lv, "a[href='#{~p"/app/#{account}"}']", "Dashboard")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/runbooks"}']")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/policies"}']")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/runs"}']")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/runners"}']")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/packs"}']")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/approvals"}']")
      refute has_element?(lv, "a[href='#{~p"/app/#{account}/agents"}']")
    end
  end

  # A landed run pushes an account past the onboarding checklist into the
  # operational dashboard — the checklist owns everything up to the first run.
  defp first_run(account, runner) do
    {:ok, _run} =
      Emisar.Runs.create_run(%{
        account_id: account.id,
        runner_id: runner.id,
        action_id: "linux.uptime",
        args: %{},
        reason: "first run",
        source: "operator"
      })
  end

  # Rows the debounced runner refresh reads, for an account past its first run
  # whose fleet holds `runner_count` runners, each advertising one action.
  defp fleet_refresh_rows(conn, runner_count) do
    {conn, _owner, account} = register_and_log_in(conn)

    runners =
      for index <- 1..runner_count do
        runner =
          Fixtures.Runners.create_runner(account_id: account.id, external_id: "host-#{index}")

        Fixtures.Catalog.create_action(runner: runner, action_id: "linux.uptime")
        runner
      end

    first_run(account, hd(runners))

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}")

    refresh_row_count(lv, %{
      event: "presence_diff",
      payload: %{joins: %{Ecto.UUID.generate() => %{metas: [%{}]}}, leaves: %{}}
    })
  end

  defp refresh_row_count(lv, event) do
    test_pid = self()
    handler = make_ref()

    :telemetry.attach(
      handler,
      [:emisar, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(test_pid, {:repo_rows, self(), rows_in(metadata.result)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    send(lv.pid, event)
    render(lv)
    drain_repo_row_count(lv.pid)

    send(lv.pid, :refresh_dashboard)
    render(lv)
    rows = drain_repo_row_count(lv.pid)
    :ok = :telemetry.detach(handler)
    rows
  end

  defp rows_in({:ok, %{num_rows: rows}}) when is_integer(rows), do: rows
  defp rows_in(_result), do: 0

  defp drain_repo_row_count(pid, rows \\ 0) do
    receive do
      {:repo_rows, ^pid, count} -> drain_repo_row_count(pid, rows + count)
      {:repo_rows, _other_pid, _count} -> drain_repo_row_count(pid, rows)
    after
      0 -> rows
    end
  end

  defp refresh_query_count(lv, event) do
    test_pid = self()
    handler = make_ref()

    :telemetry.attach(
      handler,
      [:emisar, :repo, :query],
      fn _event, _measurements, _metadata, _config ->
        send(test_pid, {:repo_query, self()})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    send(lv.pid, event)
    render(lv)
    drain_repo_query_count(lv.pid)

    send(lv.pid, :refresh_dashboard)
    render(lv)
    query_count = drain_repo_query_count(lv.pid)
    :ok = :telemetry.detach(handler)
    query_count
  end

  defp drain_repo_query_count(pid, count \\ 0) do
    receive do
      {:repo_query, ^pid} -> drain_repo_query_count(pid, count + 1)
      {:repo_query, _other_pid} -> drain_repo_query_count(pid, count)
    after
      0 -> count
    end
  end
end
