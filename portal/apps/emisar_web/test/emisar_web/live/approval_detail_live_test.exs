defmodule EmisarWeb.ApprovalDetailLiveTest do
  @moduledoc """
  The approval detail page + its decision panel. Regression coverage for
  two production crashes: a KeyError where the `decision_panel` component
  read `@grant_duration` but the call site only passed `can_decide?`, and
  a FunctionClauseError where clicking Deny submitted no `reason` but the
  handler head required `%{"reason" => reason}`.
  """
  use EmisarWeb.ConnCase, async: true
  alias Emisar.{Accounts, Approvals, Audit, Repo, Runs}
  alias Emisar.Catalog.PublishedRegistry
  alias Emisar.Runners.Runner

  defp subscribe_approvals(account) do
    assert Approvals.subscribe_account_approvals(account.id) == :ok
  end

  defp assert_approval_broadcast(lv, request) do
    request_id = request.id
    assert_receive {:approval_updated, ^request_id}
    render(lv)
  end

  defp pending_request(account, requested_by, opts \\ []) do
    {:ok, runner} =
      Runner.Changeset.register(%{
        account_id: account.id,
        name: "runner-1",
        external_id: Ecto.UUID.generate(),
        group: "default",
        hostname: "10.0.5.12"
      })
      |> Repo.insert()

    # An ordinary approvable request: the runner still advertises the action, so
    # the approve gate can re-resolve its trusted contract.
    Fixtures.Catalog.create_action(runner: runner)

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        runner_id: runner.id,
        action_id: "linux.uptime",
        source: "operator",
        reason: "needs review",
        args: %{},
        initiating_membership_id: requested_by.id,
        api_key_id: request_api_key_id(requested_by, opts),
        pack_ref: Fixtures.Catalog.default_pack_ref(),
        expected_pack_hash: Fixtures.Catalog.default_pack_hash(),
        status: :pending_approval
      })

    {:ok, request} =
      Approvals.create_request(run, "please approve",
        allow_self_approval: Keyword.get(opts, :allow_self_approval, true),
        min_approvals: Keyword.get(opts, :min_approvals, 1)
      )

    Repo.reload!(request)
  end

  # An agent key asking is the ordinary case and the only one that can mint a
  # standing grant; `api_key_id: nil` models an operator dispatching from the console.
  defp request_api_key_id(requested_by, opts) do
    case Keyword.fetch(opts, :api_key_id) do
      {:ok, api_key_id} ->
        api_key_id

      :error ->
        {_raw, key} = Fixtures.ApiKeys.create_api_key(created_by_membership_id: requested_by.id)
        key.id
    end
  end

  defp pending_execution_request(account, requested_by) do
    Fixtures.Approvals.create_execution_request(account, requested_by, executable?: true)
  end

  defp trusted_published_action(runner, pack_id, action_id) do
    pack = PublishedRegistry.get(pack_id)
    manifest = Emisar.Catalog.PackBaseline.manifest(pack_id, pack.version, pack.content_hash)
    descriptor = manifest["actions"][action_id]

    attrs =
      ~w(title description kind risk side_effects args_schema output_schema examples)a
      |> Map.new(&{&1, descriptor[Atom.to_string(&1)]})
      |> Map.merge(%{
        runner: runner,
        action_id: action_id,
        pack_id: pack_id,
        pack_version: pack.version,
        pack_hash: pack.content_hash
      })

    action =
      Fixtures.Catalog.create_action(attrs)
      |> Ecto.Changeset.change(
        summary: descriptor["summary"],
        search_terms: descriptor["search_terms"]
      )
      |> Repo.update!()

    Fixtures.Catalog.create_trusted_pack_version(
      account_id: runner.account_id,
      pack_id: pack_id,
      version: pack.version,
      hash: pack.content_hash,
      trusted_manifest: manifest
    )

    {action, "#{pack_id}@#{pack.version}/#{pack.content_hash}"}
  end

  test "renders human decision evidence and states that whole-run approval covers everything shown",
       %{
         conn: conn
       } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_execution_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Database maintenance"
    assert html =~ "Runbook plan"
    assert html =~ "parallel · up to 2 at once"
    assert html =~ "1 stage · 2 actions · 2 runners"
    assert html =~ "postgres.config_validate"
    assert html =~ "db-01"
    assert html =~ "validate-primary"
    assert html =~ "token"
    assert html =~ "[REDACTED]"
    assert has_element?(lv, ~s(#approval-plan-stage-apply [data-steps-marker="parallel"]))
    refute has_element?(lv, "#approval-plan-stage-apply [data-steps-marker=number]")
    assert html =~ "Approval covers all actions and target runners shown here."
    assert html =~ "Policy, access, and pack trust are checked again before actions run."

    assert has_element?(
             lv,
             "#approval-decision-form + #approval-decision-help",
             "Policy, access, and pack trust are checked again before actions run."
           )

    assert has_element?(
             lv,
             "#approval-decision-help a[href='/docs/policies-and-approvals']",
             "Approvals docs"
           )

    refute html =~ "additional approvers."
    assert html =~ "Approve runbook"
    refute html =~ "postgres@1.4.2/sha256:"
    refute html =~ String.duplicate("1", 64)
    refute has_element?(lv, "details", "Arguments")
    refute html =~ "Allow the agent to reuse this approval"
    refute has_element?(lv, "#grant-reuse")
  end

  test "identifies a draft test before the approver decides", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)

    request =
      Fixtures.Approvals.create_execution_request(account, owner, %{
        execution_kind: :draft_test,
        executable?: true
      })

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Draft test · Database maintenance"
    assert has_element?(lv, "a", "View run")
    assert has_element?(lv, "button", "Approve draft test")
    refute html =~ "Approve runbook"
  end

  test "labels a requester with this account's directory name", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    other_account = Fixtures.Accounts.create_account()

    _local = Fixtures.Memberships.sync_display_name(owner, "Local Contractor")

    other_membership =
      Fixtures.Memberships.create_membership(
        account_id: other_account.id,
        email: owner.email,
        role: "operator"
      )

    _other = Fixtures.Memberships.sync_display_name(other_membership, "Other Employee")
    request = pending_request(account, owner)

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Local Contractor"
    refute html =~ "Other Employee"
  end

  test "a requester with neither a name nor an email still has a visible label", %{
    conn: conn
  } do
    {conn, _owner, account} = register_and_log_in(conn)

    requester =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        display_name: nil,
        email: nil
      )

    request = pending_request(account, requester)
    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Former member"
  end

  test "a withdrawn request explains that the action did not run", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    run = Runs.peek_run_by_id(request.run_id)

    assert {:ok, _cancelled} =
             Runs.cancel_run(
               run,
               Fixtures.Subjects.subject_for(owner),
               "approval request withdrawn"
             )

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "This request was cancelled. The action did not run."
    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "cancelled")
    refute has_element?(lv, "button", "Approve")
  end

  test "approving a runbook follows the explicit non-ActionRun result branch", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_execution_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    html =
      render_submit(lv, "decide", %{
        "decision" => "approve",
        "reason" => "change window confirmed"
      })

    assert html =~ "Runbook approved. Eligible actions are being dispatched."
    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")
    assert has_element?(lv, "a[class*='bg-brand-500']", "View run")
    assert has_element?(lv, ~s([data-shot="approval-decisions"]), "change window confirmed")
    subject = Fixtures.Subjects.subject_for(owner)
    request_id = request.id

    assert {:ok, %{^request_id => %{final: event_id}}} =
             Audit.approval_event_refs([request.id], subject)

    assert has_element?(
             lv,
             ~s(a[href="/app/#{account.slug}/audit/#{event_id}"]),
             "View audit record"
           )

    refute html =~ "Approve runbook"
  end

  test "a high-risk action shows its risk pill so the approver sees the stakes", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)
    Fixtures.Catalog.create_action(runner: runner, action_id: "linux.reboot", risk: "high")

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "linux.reboot",
        source: "operator",
        reason: "rolling restart",
        args: %{},
        pack_ref: Fixtures.Catalog.default_pack_ref(),
        expected_pack_hash: Fixtures.Catalog.default_pack_hash()
      })

    {:ok, request} = Approvals.create_request(run, "please approve")

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    # The risk is proven against the frozen pack and rendered as a pill.
    assert html =~ "high"
  end

  test "the decision surface renders the agent's snapshotted evidence/expected chain",
       %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "linux.uptime",
        source: "mcp",
        reason: "restart the stuck worker\nafter the queue drains",
        evidence: "run 0f9c showed the queue depth climbing for 20m",
        expected: "queue depth drops to zero within a minute",
        args: %{},
        status: :pending_approval
      })

    {:ok, request} = Approvals.create_request(run, run.reason)

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The reason keeps its line breaks, like evidence and expected outcome.
    assert html =~
             ~s(<span class="whitespace-pre-wrap">restart the stuck worker\nafter the queue drains</span>)

    assert html =~ "Evidence"
    assert html =~ "run 0f9c showed the queue depth climbing for 20m"
    assert html =~ "Expected"
    assert html =~ "queue depth drops to zero within a minute"
  end

  test "shows the resolved command when the pinned pack hash matches ours", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)

    {action, pack_ref} =
      trusted_published_action(runner, "cloud-init", "cloud-init.single_module")

    # A runner's advertisement is mutable, so it is deliberately forged here:
    # a different default and a `sensitive` flag the published pack does not
    # declare. Neither may reach the preview.
    forged_args_schema = %{
      "args" => [
        %{"name" => "module", "type" => "string", "required" => true},
        %{"name" => "frequency", "type" => "string", "default" => "forged", "sensitive" => true}
      ]
    }

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "cloud-init.single_module",
        source: "operator",
        reason: "re-run module",
        args: %{"module" => "ssh"},
        pack_ref: pack_ref,
        expected_pack_hash: PublishedRegistry.get("cloud-init").content_hash
      })

    {:ok, request} = Approvals.create_request(run, "please approve")

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The omitted `frequency` falls back to the PUBLISHED pack's declared
    # default — exactly what the runner will do — so the approver sees the full
    # command, not just args, and not the advertisement's version of either.
    assert html =~ "cloud-init single --name=ssh --frequency=always"
    assert has_element?(lv, "#approval-command-#{request.id}")
    refute html =~ "forged"
    refute html =~ "[REDACTED]"

    action |> Ecto.Changeset.change(args_schema: forged_args_schema) |> Repo.update!()
    send(lv.pid, {:pack_trust_changed, account.id})
    html = render(lv)
    assert html =~ "Action changed"
    refute has_element?(lv, "#approval-command-#{request.id}")
    assert has_element?(lv, "#approval-raw-args-#{request.id}")
    refute html =~ "forged"
  end

  test "withholds the command when the request has no frozen pack hash",
       %{conn: conn} do
    # Even a currently trusted advertisement cannot prove what an old unpinned
    # request reviewed. Keep its stored arguments, not a newly resolved command.
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)

    {_action, pack_ref} =
      trusted_published_action(runner, "linux-core", "linux.systemctl_restart")

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "linux.systemctl_restart",
        source: "operator",
        reason: "restart the api",
        args: %{"unit" => "checkout-api.service"},
        pack_ref: pack_ref,
        expected_pack_hash: nil
      })

    {:ok, request} = Approvals.create_request(run, "please approve")

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ "systemctl restart checkout-api.service"
    refute has_element?(lv, "#approval-command-#{request.id}")
    assert has_element?(lv, "#approval-raw-args-#{request.id}", "checkout-api.service")
  end

  test "hides the command when the pinned hash differs from our published bytes",
       %{conn: conn} do
    # The pinned hash is authoritative: a drift must never be papered over by
    # an advertisement that names our bytes. No command; args still show.
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)
    pack = PublishedRegistry.get("cloud-init")

    Fixtures.Catalog.create_action(
      runner: runner,
      action_id: "cloud-init.single_module",
      pack_id: "cloud-init",
      pack_hash: pack.content_hash,
      kind: "exec",
      args_schema: %{"args" => [%{"name" => "module", "type" => "string"}]}
    )

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "cloud-init.single_module",
        source: "operator",
        reason: "re-run module",
        args: %{"module" => "ssh"},
        expected_pack_hash: "sha256:#{String.duplicate("0", 64)}"
      })

    {:ok, request} = Approvals.create_request(run, "please approve")

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ "what the runner will execute"
    assert html =~ "ssh"
  end

  test "hides the command when the runner advertises no pack hash", %{conn: conn} do
    # An older runner that names no bytes proves nothing, and a matching
    # version is not a substitute — the preview stays off rather than promise a
    # command line we cannot tie to the pack on the host.
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)
    pack = PublishedRegistry.get("cloud-init")

    Fixtures.Catalog.create_action(
      runner: runner,
      action_id: "cloud-init.single_module",
      pack_id: "cloud-init",
      pack_version: pack.version,
      kind: "exec",
      args_schema: %{"args" => [%{"name" => "module", "type" => "string"}]}
    )

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "cloud-init.single_module",
        source: "operator",
        reason: "re-run module",
        args: %{"module" => "ssh"},
        expected_pack_hash: pack.content_hash
      })

    {:ok, request} = Approvals.create_request(run, "please approve")

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ "what the runner will execute"
    assert html =~ "ssh"
  end

  test "shows exact decimals while redacting sensitive arguments", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)

    Fixtures.Catalog.create_action(
      runner: runner,
      action_id: "database.scale",
      args_schema: %{
        "args" => [
          %{"name" => "ratio", "type" => "number"},
          %{"name" => "token", "type" => "string", "sensitive" => true}
        ]
      }
    )

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "database.scale",
        source: "mcp",
        reason: "scale precisely",
        args_raw: ~s({"ratio":0.1234567890123456789,"token":"secret-value"}),
        sensitive_arg_names: ["token"]
      })

    {:ok, request} = Approvals.create_request(run, "please approve")
    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "0.1234567890123456789"
    assert html =~ "[REDACTED]"
    refute html =~ "0.12345678901234568"
    refute html =~ "secret-value"
  end

  test "renders the resolved command from the redacted arguments", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)

    # The pack's own schema does NOT declare `module` sensitive, so only the
    # run's recorded sensitivity can keep the value out of the command line.
    {action, pack_ref} =
      trusted_published_action(runner, "cloud-init", "cloud-init.single_module")

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "cloud-init.single_module",
        source: "operator",
        reason: "re-run module",
        args_raw: ~s({"module":"secret-module-value"}),
        sensitive_arg_names: ["module"],
        pack_ref: pack_ref,
        expected_pack_hash: PublishedRegistry.get("cloud-init").content_hash
      })

    {:ok, request} = Approvals.create_request(run, "please approve")

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # Shell-quoted because the placeholder carries brackets — the same quoting
    # the runner applies, so the preview still reads as the real command.
    assert html =~ "cloud-init single &#39;--name=[REDACTED]&#39; --frequency=always"
    refute html =~ "secret-module-value"

    action |> Ecto.Changeset.change(args_schema: %{"args" => []}) |> Repo.update!()
    send(lv.pid, {:pack_trust_changed, account.id})
    html = render(lv)
    assert html =~ "Action changed"
    assert html =~ "[REDACTED]"
    refute html =~ "secret-module-value"
    refute has_element?(lv, "#approval-command-#{request.id}")
  end

  test "hides both the arguments and the command when they no longer decode", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)

    Fixtures.Catalog.create_action(
      runner: runner,
      action_id: "cloud-init.single_module",
      pack_id: "cloud-init",
      pack_hash: PublishedRegistry.get("cloud-init").content_hash,
      kind: "exec",
      args_schema: %{"args" => [%{"name" => "module", "type" => "string", "required" => true}]}
    )

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        initiating_membership_id: owner.id,
        runner_id: runner.id,
        action_id: "cloud-init.single_module",
        source: "operator",
        reason: "re-run module",
        args: %{"module" => "ssh"},
        status: :pending_approval,
        expected_pack_hash: PublishedRegistry.get("cloud-init").content_hash
      })

    {:ok, request} = Approvals.create_request(run, "please approve")
    Fixtures.Runs.put_malformed_args_raw(run, ~s({"canary":"secret-value",}))

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ "secret-value"
    refute html =~ "canary"
    refute html =~ "what the runner will execute"
  end

  test "renders the decision panel for a decider without crashing", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The panel renders the approve form (owner can decide) — this is the
    # exact path that raised KeyError on `@grant_duration` in production.
    assert html =~ "Your decision"

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    # The reuse-window duration select renders its options and defaults to
    # "once" (the tracked @grant_duration), which keeps the grant fields hidden.
    assert html =~ ~s(name="duration")
    assert html =~ "This run only"
    assert html =~ "90 days"
    assert html =~ ~r/<option(?=[^>]*\bvalue="once")(?=[^>]*\bselected)[^>]*>/
    # A held request shows when it auto-cancels so the decider can triage.
    assert html =~ "Expires"
    assert html =~ "expires"
    # Both decision buttons guard the most consequential click against a
    # double-submit.
    assert has_element?(lv, "button[phx-disable-with]", "Approve")
    assert has_element?(lv, "button[phx-disable-with]", "Deny")
  end

  test "the duration menu hides options above the account's grant-lifetime cap", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    # Cap standing grants at 1 day — the 30/90-day windows must not be offered.
    Fixtures.Accounts.set_max_grant_lifetime_seconds(account, 86_400)

    request = pending_request(account, owner)

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "This run only"
    assert html =~ "1 day"
    refute html =~ "30 days"
    refute html =~ "90 days"
  end

  test "cap 0 replaces the reuse menu with the standing-grants-disabled note", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    Fixtures.Accounts.set_max_grant_lifetime_seconds(account, 0)

    request = pending_request(account, owner)

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # No dead one-option select — the note says why the affordance is gone.
    refute html =~ "Allow the agent to reuse this approval"
    assert html =~ "Standing grants are disabled. Each approval is single-use."
  end

  test "the decide panel carries a live expiry countdown that lapses server-side", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The countdown is a JS hook seeded with the request's expiry (so it can tick)
    # and a lapse event (so it can flip the server to the terminal state at zero).
    assert html =~ ~s(phx-hook="ExpiryCountdown")
    assert html =~ ~s(data-lapsed-event="expiry_lapsed")
    assert html =~ DateTime.to_iso8601(request.expires_at)

    # The no-JS first paint renders from the remaining seconds Approvals
    # projected — the page never diffs the raw timestamp itself.
    assert html =~ ~r/Expires in 2[34]h/

    # Firing the lapse event re-fetches server-side; a still-future request stays in
    # the Decide panel — the server clock decides, not a (possibly skewed) client.
    lv |> element("#expiry-countdown-#{request.id}") |> render_hook("expiry_lapsed")
    assert has_element?(lv, "button", "Approve")
  end

  test "choosing a reuse window reveals the grant scope fields", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # Defaults to "once" (no grant) → Match / Limit-to fields hidden.
    refute html =~ "Same arguments only"

    # Pick a real duration → grant_duration threads back into the panel.
    changed =
      lv
      |> element("form[phx-change='grant_form_changed']")
      |> render_change(%{"duration" => "one_day"})

    assert changed =~ "Same arguments only"
    # The picked duration round-trips into the value-bound select (the LV
    # tracks it as @grant_duration), and the scope picker appears.
    assert changed =~ ~r/<option(?=[^>]*\bvalue="one_day")(?=[^>]*\bselected)[^>]*>/
    assert changed =~ ~s(name="scope")
  end

  test "approving a run turns its header link into the page's accented next step", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    run_link = ~s(a[href="#{~p"/app/#{account}/runs/#{request.run_id}"}"])

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, run_link, "View run")
    refute has_element?(lv, run_link <> "[class*='bg-brand-500']")

    lv
    |> form("#approval-decision-form")
    |> render_submit(%{"decision" => "approve"})

    assert has_element?(lv, run_link <> "[class*='bg-brand-500']", "View run")
  end

  test "an operator-dispatched run offers no reuse and approves for this run only", %{
    conn: conn
  } do
    # Approvals mints a standing grant only for an agent-key run, so a console run
    # must neither offer reuse nor claim a grant, even if a window is posted.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, api_key_id: nil)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    refute has_element?(lv, "#grant-reuse")
    refute html =~ "Standing grants are disabled"

    html =
      lv
      |> form("#approval-decision-form")
      |> render_submit(%{"decision" => "approve", "duration" => "one_day"})

    assert html =~ "Approved for this run only."
    refute html =~ "Standing grant active"
  end

  test "the reuse disclosure stays open while the decision form is edited", %{conn: conn} do
    # Every keystroke posts `grant_form_changed`, and a re-render strips the
    # browser-set `<details open>` — the section slammed shut on the operator
    # the moment they typed a note or picked a window. The open state is
    # server-owned now, so each re-render puts `open` back.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    refute html =~ ~r/<details[^>]*\bid="grant-reuse"[^>]*\bopen\b/

    opened = lv |> element("#grant-reuse > summary") |> render_click()
    assert opened =~ ~r/<details[^>]*\bid="grant-reuse"[^>]*\bopen\b/

    changed =
      lv
      |> element("form[phx-change='grant_form_changed']")
      |> render_change(%{"reason" => "Ack from the on-call DBA.", "duration" => "one_day"})

    assert changed =~ ~r/<details[^>]*\bid="grant-reuse"[^>]*\bopen\b/

    # The same click closes it again — the server flip mirrors the native
    # toggle rather than fighting it.
    closed = lv |> element("#grant-reuse > summary") |> render_click()
    refute closed =~ ~r/<details[^>]*\bid="grant-reuse"[^>]*\bopen\b/
  end

  test "adjusting the reuse window keeps the note, match, and cap already entered", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    form = element(lv, "form[phx-change='grant_form_changed']")

    note = "Checked with the on-call DBA; replica lag is back under 1s."

    render_change(form, %{"duration" => "one_day", "reason" => note})

    # Widening the match and then changing the duration re-renders the whole
    # panel. Every field the operator filled has to come back — these were
    # uncontrolled, so a duration tweak silently cleared the note and snapped
    # the match back to the narrow default.
    changed =
      render_change(form, %{
        "duration" => "thirty_days",
        "reason" => note,
        "scope" => "any_args",
        "max_uses" => "5"
      })

    assert changed =~ note
    assert changed =~ ~r/<option(?=[^>]*\bvalue="any_args")(?=[^>]*\bselected)[^>]*>/
    assert changed =~ ~r/<input(?=[^>]*\bname="max_uses")(?=[^>]*\bvalue="5")[^>]*>/
  end

  test "a crafted use cap is refused at the form, settling nothing", %{conn: conn} do
    # The page posts raw values; Approvals owns what they mean. A cap it can't
    # type must come back as a fixable input error — not the stale-state path,
    # which would flip the panel to history for a request nobody decided.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    note = "Capping this while we watch replica lag."

    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{
        "decision" => "approve",
        "reason" => note,
        "duration" => "one_day",
        "scope" => "any_args",
        "max_uses" => "0"
      })

    assert html =~ "Enter a whole number of at least 1, or leave blank for no use limit."
    refute html =~ "Refresh to see the request"

    # Still decidable, still holding every value the operator typed.
    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    assert html =~ note
    assert html =~ ~r/<option(?=[^>]*\bvalue="one_day")(?=[^>]*\bselected)[^>]*>/
    assert html =~ ~r/<option(?=[^>]*\bvalue="any_args")(?=[^>]*\bselected)[^>]*>/
    assert html =~ ~r/<input(?=[^>]*\bname="max_uses")(?=[^>]*\bvalue="0")[^>]*>/

    assert %{status: :pending, decided_by_membership_id: nil} = Repo.reload!(request)
  end

  test "a crafted reuse window is refused before any decision is recorded", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{"decision" => "approve", "reason" => "", "duration" => "forever"})

    assert html =~ "Choose a duration from the list."

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    assert %{status: :pending} = Repo.reload!(request)
  end

  test "a crafted match scope is refused before any decision is recorded", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{
        "decision" => "approve",
        "reason" => "",
        "duration" => "one_day",
        "scope" => "everything"
      })

    assert html =~ "Choose which arguments the grant allows."

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    assert %{status: :pending} = Repo.reload!(request)
  end

  test "editing the form clears a previous rejection's message", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    lv
    |> form("form[phx-submit='decide']", %{})
    |> render_submit(%{"decision" => "approve", "duration" => "one_day", "max_uses" => "0"})

    changed =
      lv
      |> element("form[phx-change='grant_form_changed']")
      |> render_change(%{"duration" => "one_day", "max_uses" => "2"})

    refute changed =~ "Enter a whole number of at least 1"
  end

  test "a refused self-approval keeps the note so it can be reused on Deny", %{conn: conn} do
    # A policy that forbids self-approval refuses the requester's approve but
    # leaves the panel live (denying your own request is fine), so the
    # justification they typed must survive the refusal.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, allow_self_approval: false)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    note = "Rolling back the migration instead — see incident 4412."

    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{"decision" => "approve", "reason" => note})

    assert html =~ "You can&#39;t approve your own request, or one made with a key you issued."
    assert html =~ note
  end

  test "a note carrying an invisible formatting character is refused inline and kept", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    note = "Checked with the on-call​ lead."

    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{"decision" => "approve", "reason" => note})

    assert html =~ "Remove invisible formatting characters, such as those pasted from chat."
    refute html =~ "Refresh the page to check"
    assert html =~ note
    assert %Approvals.Request{status: :pending} = Repo.reload!(request)
  end

  test "the issuer of the requesting service account's key is self-blocked and offered override",
       %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

    {_raw, key} =
      Fixtures.ApiKeys.create_api_key(
        created_by_membership_id: service_account.id,
        issued_by_membership_id: owner.id
      )

    request =
      pending_request(account, service_account,
        allow_self_approval: false,
        api_key_id: key.id
      )

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Policy doesn&#39;t allow you to approve your own request."
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
    assert has_element?(lv, "[data-shot=approval-override]")
  end

  test "a self-blocked requester gets deny-only copy, no Approve affordance", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, allow_self_approval: false)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The intro must not describe the Approve button (or the reuse offer)
    # the self-blocked requester never sees — only the Deny they still have.
    assert html =~ "Policy doesn&#39;t allow you to approve your own request."
    assert html =~ "Another approver is needed."
    assert html =~ "You can still deny this request."
    refute html =~ "Approval applies to this run only"
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
    refute html =~ "Allow the agent to reuse this approval"
  end

  test "the disconnected (dead) render shows the shared loading state", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    dead = conn |> get(~p"/app/#{account}/approvals/#{request.id}") |> html_response(200)

    assert dead =~ "Loading…"
    refute dead =~ "Loading approval"
  end

  test "the free-text decision controls each have an accessible name", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The ONE decision note is placeholder-only by design, so it carries an
    # aria-label (a placeholder is not an accessible name for AT).
    assert html =~ ~s(aria-label="Decision note")

    # The max-uses input is only shown once a real grant window is picked; it
    # gets a visible eyebrow label associated by for/id.
    changed =
      lv
      |> element("form[phx-change='grant_form_changed']")
      |> render_change(%{"duration" => "one_day"})

    assert changed =~ ~s(<label for="grant_max_uses")
    assert changed =~ ~s(id="grant_max_uses")
    assert changed =~ ~s(name="max_uses")
  end

  test "denying does not crash when the form carries no reason", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    subscribe_approvals(account)

    # The reason textarea is optional — an empty submit still denies (this
    # path once raised FunctionClauseError on the missing `reason`).
    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{"decision" => "deny"})

    assert html =~ "Denied."
    assert_approval_broadcast(lv, request)
  end

  test "a denied request leads with the verdict callout, no live decide panel", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    subscribe_approvals(account)

    html =
      lv
      |> form("form[phx-submit='decide']", %{"reason" => "duplicate of an earlier run"})
      |> render_submit(%{"decision" => "deny"})

    # The outcome LEADS the page (verdict callout carries the note); the live
    # decide panel is gone once the request is settled.
    assert html =~ "Denied"
    assert html =~ "duplicate of an earlier run"
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
    assert Repo.reload!(request).decision_reason == "duplicate of an earlier run"
    assert_approval_broadcast(lv, request)
  end

  test "an expired request explains expiry without calling it a denial, no decide panel", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    request
    |> Ecto.Changeset.change(
      status: :expired,
      expires_at: DateTime.add(DateTime.utc_now(), -3600, :second)
    )
    |> Repo.update!()

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, ".text-amber-300", "expired")
    assert html =~ "This request expired before it received all required approvals."
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
  end

  test "a lapsed request the sweeper hasn't expired yet reads expired, never pending", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    # Still :pending in the DB — only the expiry has lapsed. The page must
    # normalize everywhere: a "pending" status badge above an
    # message explaining that the request expired would contradict itself.
    request
    |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -3600, :second))
    |> Repo.update!()

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "This request expired before it received all required approvals."
    refute html =~ ~r/pending/i
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
  end

  test "a decision that lost a race to expiry re-fetches and flips the panel", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    # The request expires out from under the open page — its live broadcast
    # hasn't arrived yet, so simulate by expiring the row directly, then
    # deciding (approve and deny share the decision_failed defense).
    request
    |> Ecto.Changeset.change(
      status: :expired,
      expires_at: DateTime.add(DateTime.utc_now(), -3600, :second)
    )
    |> Repo.update!()

    html =
      lv
      |> form("form[phx-submit='decide']", %{"reason" => ""})
      |> render_submit(%{"decision" => "deny"})

    assert html =~ "expired before your decision was saved"
    # The form flipped to decision-history — no interactive decision left.
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
  end

  test "revoked pack access blocks a stale denial and keeps the request readable", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)

    owner
    |> Fixtures.Memberships.force_role("admin")

    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    {:ok, revoked_access} =
      Accounts.RunnerAccess.new(:all, [], [], :restricted, ["postgres"])

    Fixtures.Memberships.force_runner_access(owner, revoked_access)

    lv
    |> form("form[phx-submit='decide']", %{})
    |> render_submit(%{"decision" => "deny"})

    assert has_element?(lv, "#approval-access-required")
    assert has_element?(lv, "#approval-decision-form button[value=deny][disabled]")
    assert has_element?(lv, "#approval-decision-form button[value=approve][disabled]")
    assert Repo.reload!(request).status == :pending
  end

  test "approving a run whose signature aged out shows the re-issue prompt", %{conn: conn} do
    {conn, _approver, account} = register_and_log_in(conn)

    {:ok, runner} =
      %{
        account_id: account.id,
        name: "signer",
        external_id: Ecto.UUID.generate(),
        group: "default",
        hostname: "10.0.5.9"
      }
      |> Runner.Changeset.register()
      |> Repo.insert()

    # Enforcing runner, 1h freshness window; the parked run's signature is 2h old.
    {:ok, runner} =
      Emisar.Runners.apply_state(runner, %{
        "enforce_signatures" => true,
        "max_attestation_age_seconds" => 3600
      })

    Fixtures.Catalog.create_action(runner: runner)

    stale = DateTime.utc_now() |> DateTime.add(-7200, :second) |> DateTime.to_iso8601()

    %{attestation: attestation} =
      Fixtures.Runs.signed_attestation(
        issued_at: stale,
        pack_ref: Fixtures.Catalog.default_pack_ref()
      )

    requester = Fixtures.Memberships.create_membership(account_id: account.id)

    run =
      Fixtures.Runs.create_signed_run(%{
        account_id: account.id,
        initiating_membership_id: requester.id,
        runner_id: runner.id,
        action_id: "linux.uptime",
        source: "mcp",
        args: %{},
        pack_ref: Fixtures.Catalog.default_pack_ref(),
        expected_pack_hash: Fixtures.Catalog.default_pack_hash(),
        status: :pending_approval,
        attestation: attestation
      })

    {:ok, request} = Approvals.create_request(run, "please")

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    html =
      lv
      |> form("form[phx-submit='decide']", %{"reason" => "go"})
      |> render_submit(%{"decision" => "approve"})

    # The gate refuses up front with the actionable re-issue prompt, not a
    # generic "didn't record" — and the run is never finalized/dispatched.
    assert html =~ "This signed request expired."
    assert html =~ "Send a new request from your AI app."
    assert Repo.reload!(request).status == :pending
  end

  test "a request whose action is already gone offers only Deny", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    runner_id = Repo.reload!(request).context["runner_id"]
    Fixtures.Catalog.delete_actions_for_runner(runner_id)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Action unavailable"
    assert html =~ "linux.uptime"
    assert html =~ "Restore the action, then recheck."
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
    refute html =~ "Allow the agent to reuse this approval"
    assert has_element?(lv, "button", "Deny")
  end

  test "Recheck restores a missing action without losing the note, reuse choices, or override reason",
       %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 2)
    runner = Repo.get!(Runner, request.context["runner_id"])
    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    render_hook(lv, "toggle_grant_reuse", %{})

    render_hook(lv, "grant_form_changed", %{
      "reason" => "Reviewed the impact",
      "duration" => "one_hour",
      "scope" => "any_args",
      "max_uses" => "3"
    })

    render_hook(lv, "override_form_changed", %{"reason" => "Emergency review"})
    Fixtures.Catalog.delete_actions_for_runner(runner.id)
    send(lv.pid, {:pack_trust_changed, account.id})
    assert render(lv) =~ "Action unavailable"
    assert has_element?(lv, "button", "Deny")

    # Controls hidden by the blockage are absent from this form change. Their
    # saved values must survive while the operator continues editing the note.
    render_hook(lv, "grant_form_changed", %{"reason" => "Reviewed the impact again"})
    Fixtures.Catalog.create_action(runner: runner)
    lv |> element("#approval-availability button", "Recheck") |> render_click()

    refute has_element?(lv, "#approval-availability")
    assert has_element?(lv, "#approval-decision-form textarea", "Reviewed the impact again")
    assert has_element?(lv, "#grant-reuse[open]")
    assert has_element?(lv, ~s(select[name=duration] option[value=one_hour][selected]))
    assert has_element?(lv, ~s(select[name=scope] option[value=any_args][selected]))
    assert has_element?(lv, ~s(input[name=max_uses][value="3"]))
    assert has_element?(lv, "#override-reason", "Emergency review")
    assert has_element?(lv, "#approval-decision-form button[value=approve]")
    assert Repo.reload!(request).status == :pending

    assert {:ok, []} =
             Approvals.list_decisions_for_request(
               request,
               Fixtures.Subjects.subject_for(owner)
             )
  end

  test "changed advertisement facts disappear until the frozen action is proven again", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    subject = Fixtures.Subjects.subject_for(owner)
    runner = Repo.get!(Runner, request.context["runner_id"])
    {:ok, action} = Emisar.Catalog.fetch_action_by_id("linux.uptime", runner.id, subject)
    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    assert html =~ action.description
    assert has_element?(lv, "#approval-#{request.id}-risk-tt", "low")

    action
    |> Ecto.Changeset.change(description: "Changed advertisement after review", risk: :critical)
    |> Repo.update!()

    send(lv.pid, {:pack_trust_changed, account.id})
    html = render(lv)
    assert html =~ "Action changed"
    refute html =~ "Changed advertisement after review"
    refute html =~ action.description
    refute has_element?(lv, "#approval-#{request.id}-risk")
    refute has_element?(lv, "#approval-decision-form button[value=approve]")

    Fixtures.Catalog.create_action(runner: runner)
    html = lv |> element("#approval-availability button", "Recheck") |> render_click()
    refute has_element?(lv, "#approval-availability")
    assert html =~ action.description
    assert has_element?(lv, "#approval-#{request.id}-risk-tt", "low")
    assert has_element?(lv, "#approval-decision-form button[value=approve]")
  end

  test "a concluded approval does not present a later advertisement as its reviewed action", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    subject = Fixtures.Subjects.subject_for(owner)
    {:ok, {_request, _run}} = Approvals.deny_request(request, subject, "Not needed")

    {:ok, action} =
      Emisar.Catalog.fetch_action_by_id("linux.uptime", request.context["runner_id"], subject)

    action
    |> Ecto.Changeset.change(description: "Different work now", risk: :critical)
    |> Repo.update!()

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    assert html =~ "Not needed"
    refute html =~ "Different work now"
    refute has_element?(lv, "#approval-#{request.id}-risk")
    refute has_element?(lv, "#approval-decision-panel")
  end

  test "Recheck distinguishes a catalog inspection failure from a missing action", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    permission = Emisar.Catalog.Authorizer.view_catalog_permission()

    :sys.replace_state(lv.pid, fn state ->
      update_in(state.socket.assigns.current_subject.permissions, &MapSet.delete(&1, permission))
    end)

    html = render_hook(lv, "recheck", %{})
    assert html =~ "Couldn&#39;t check availability"
    refute html =~ "no longer reports a required action"
    refute has_element?(lv, "#approval-decision-form button[value=approve]")
    assert has_element?(lv, "button", "Deny")

    :sys.replace_state(lv.pid, fn state ->
      update_in(state.socket.assigns.current_subject.permissions, &MapSet.put(&1, permission))
    end)

    lv |> element("#approval-availability button", "Recheck") |> render_click()
    refute has_element?(lv, "#approval-availability")
    assert has_element?(lv, "#approval-decision-form button[value=approve]")
  end

  test "a recorded vote still shows a later blockage and can recheck without another vote", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 2)
    runner = Repo.get!(Runner, request.context["runner_id"])
    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    render_hook(lv, "approve", %{"reason" => "Reviewed"})
    assert render(lv) =~ "Your approval is recorded"

    Fixtures.Catalog.delete_actions_for_runner(runner.id)
    send(lv.pid, {:pack_trust_changed, account.id})
    html = render(lv)
    assert html =~ "Action unavailable"
    assert html =~ "Your approval is recorded"

    Fixtures.Catalog.create_action(runner: runner)
    lv |> element("#approval-availability button", "Recheck") |> render_click()
    refute has_element?(lv, "#approval-availability")

    assert {:ok, [_decision]} =
             Approvals.list_decisions_for_request(
               request,
               Fixtures.Subjects.subject_for(owner)
             )

    assert Repo.reload!(request).status == :pending
  end

  test "a relevant runner reconnect refreshes availability while unrelated trust events do not",
       %{
         conn: conn
       } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    runner = Repo.get!(Runner, request.context["runner_id"])
    Fixtures.Catalog.delete_actions_for_runner(runner.id)
    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    Fixtures.Catalog.create_action(runner: runner)

    send(lv.pid, {:pack_trust_changed, Ecto.UUID.generate()})
    assert render(lv) =~ "Action unavailable"

    send(lv.pid, %{
      event: "presence_diff",
      payload: %{joins: %{runner.id => %{metas: [%{}]}}, leaves: %{}}
    })

    refute render(lv) =~ "Action unavailable"
    assert has_element?(lv, "#approval-decision-form button[value=approve]")
  end

  test "Recheck respects access revoked while the page is open", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    Fixtures.Memberships.force_role(owner, "admin")
    request = pending_request(account, owner)
    Fixtures.Catalog.delete_actions_for_runner(request.context["runner_id"])
    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    {:ok, access} = Accounts.RunnerAccess.new(:all, [], [], :restricted, ["another-pack"])
    Fixtures.Memberships.force_runner_access(owner, access)

    lv |> element("#approval-availability button", "Recheck") |> render_click()
    assert has_element?(lv, "#approval-access-required")
    assert has_element?(lv, "#approval-decision-form button[value=deny][disabled]")
    assert Repo.reload!(request).status == :pending
  end

  test "a changed runbook action can be restored without cancelling its frozen execution", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_execution_request(account, owner)
    subject = Fixtures.Subjects.subject_for(owner)

    {:ok, [target | _]} =
      Emisar.Runbooks.approval_targets_for_execution(request.runbook_execution_id, account.id)

    {:ok, action} =
      Emisar.Catalog.fetch_action_by_id("postgres.config_validate", target.runner_id, subject)

    action |> Ecto.Changeset.change(description: "Changed since review") |> Repo.update!()

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    assert html =~ "Action changed"
    assert html =~ "submit a new request for the changed action"
    refute has_element?(lv, "#approval-decision-form button[value=approve]")
    assert has_element?(lv, "button", "Deny")

    Repo.reload!(action)
    |> Ecto.Changeset.change(description: action.description)
    |> Repo.update!()

    lv |> element("#approval-availability button", "Recheck") |> render_click()
    refute has_element?(lv, "#approval-availability")
    assert has_element?(lv, "#approval-decision-form button[value=approve]", "Approve runbook")
    assert Repo.reload!(request).status == :pending

    assert Repo.get!(Emisar.Runbooks.RunbookExecution, request.runbook_execution_id).status ==
             :pending_approval
  end

  test "an action deleted while the page is open maps the approve refusal into the same state",
       %{conn: conn} do
    # The race the domain gate exists for: the page mounted against a live
    # contract, the runner stopped advertising the action, and the operator
    # clicked Approve. The refusal must read as the unavailable state, not a
    # generic "didn't record", and must leave the request decidable.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    runner_id = Repo.reload!(request).context["runner_id"]
    Fixtures.Catalog.delete_actions_for_runner(runner_id)

    note = "Confirmed with the on-call engineer."

    html =
      lv
      |> form("form[phx-submit='decide']", %{})
      |> render_submit(%{"decision" => "approve", "reason" => note})

    assert html =~ "Restore the action, then recheck."
    assert html =~ "Action unavailable"
    assert html =~ note
    refute has_element?(lv, "#approval-decision-form button[name=decision][value=approve]")
    assert has_element?(lv, "button", "Deny")
    assert Repo.reload!(request).status == :pending
    refute_receive {:cloud_to_runner, _generation, _}, 100
  end

  test "runner admission denial blocks approval but keeps the pending request deniable", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)
    subject = Fixtures.Subjects.subject_for(owner)

    {:ok, action} =
      Emisar.Catalog.fetch_action_by_id("linux.uptime", request.context["runner_id"], subject)

    Fixtures.Catalog.set_admission_allowed(action, false)
    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Denied by runner admission"
    assert has_element?(lv, "#approval-availability", "Review the host policy, then recheck.")
    refute has_element?(lv, "#approval-decision-form button[value=approve]")
    assert has_element?(lv, "#approval-decision-form button[value=deny]:not([disabled])", "Deny")
    refute html =~ "Required executable missing"
    assert Repo.reload!(request).status == :pending
  end

  test "warns when the target runner is offline (queues on approve)", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    # pending_request/2 targets a freshly-registered runner that never connects,
    # so the decision panel surfaces the shared offline notice.
    request = pending_request(account, owner)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Runner offline"
    assert html =~ "The runner is offline. The run can start only"

    run = Repo.get!(Runs.ActionRun, request.run_id)

    send(lv.pid, %{
      event: "presence_diff",
      payload: %{joins: %{run.runner_id => %{metas: [%{}]}}, leaves: %{}}
    })

    refute render(lv) =~ "Runner offline"
  end

  test "a nonexistent request id redirects to the approvals list with a flash", %{conn: conn} do
    # `fetch_approval_request_by_id` returns {:error,:not_found}
    # for an unknown id; mount redirects to /approvals rather than rendering a
    # half-empty detail page.
    {conn, _owner, account} = register_and_log_in(conn)

    dest = ~p"/app/#{account}/approvals"

    assert {:error, {:live_redirect, %{to: ^dest}}} =
             live(conn, ~p"/app/#{account}/approvals/#{Ecto.UUID.generate()}")
  end

  test "another account's request id is a 404 (redirect), not a 403", %{conn: conn} do
    # the URL carries account A's slug (the member is in A),
    # but the request id belongs to account B. `for_subject` scopes the fetch to A
    # → {:error,:not_found} → the same "Approval not found." redirect as a
    # nonexistent id (no tenant-existence leak, 404 not 403).
    {conn, _owner, account} = register_and_log_in(conn)

    {_b_conn, b_owner, b_account} = register_and_log_in(build_conn())
    foreign_request = pending_request(b_account, b_owner)

    dest = ~p"/app/#{account}/approvals"

    assert {:error, {:live_redirect, %{to: ^dest}}} =
             live(conn, ~p"/app/#{account}/approvals/#{foreign_request.id}")
  end

  test "a multi-approver request shows the N-of-M tally and the per-vote Decisions card", %{
    conn: conn
  } do
    # (multi side) — a request needing 3 distinct approvals
    # surfaces the "Approvals" meta tally AND, once a vote is recorded, the
    # per-vote Decisions card (both gated on `min_approvals > 1`). A first
    # sub-threshold approve by a distinct operator leaves it pending with one vote.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    request
    |> Ecto.Changeset.change(min_approvals: 3)
    |> Repo.update!()

    # A different operator records the first (of three) approvals — stays pending.
    # A distinct full_name so the Decisions card's decider label is unambiguous
    # (every fixture user is otherwise "Test User").

    approver =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "operator",
        display_name: "Casey Approver"
      )

    {:ok, {%Approvals.Request{status: :pending}, :pending}} =
      Approvals.approve_request(
        request,
        Fixtures.Subjects.subject_for(approver),
        "first"
      )

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    # The header owns the tally; the decision panel does not repeat it.
    assert html =~ "1 of 3"
    refute html =~ "additional approvers."
    assert has_element?(lv, "#approval-decision-form + #approval-decision-help")
    # …and the Decisions card lists the recorded vote attributed to its decider.
    assert html =~ "Decisions"
    assert html =~ "Casey Approver"

    html =
      lv
      |> form("#approval-decision-form")
      |> render_submit(%{"decision" => "approve"})

    assert html =~ "Approval recorded. 2/3 required approvals received."
    assert html =~ "2 of 3"
    refute html =~ "additional approvers."
    assert Repo.reload!(request).status == :pending
  end

  test "an owner chooses the approval override from the split action and sees the exception ledger",
       %{
         conn: conn
       } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 3)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ "Break-glass approval"
    assert html =~ "0 of 3"

    assert has_element?(
             lv,
             ~s(#approval-action-split-primary[name="decision"][value="approve"]),
             "Approve"
           )

    assert has_element?(
             lv,
             "#approval-action-split-menu button",
             "Approve with override"
           )

    assert has_element?(lv, "#override-approval-reviews", "Approve with override?")
    refute has_element?(lv, "#override-approval-reviews-form")

    assert has_element?(
             lv,
             "#override-approval-reviews button[disabled]",
             "Approve with override"
           )

    lv
    |> form("#approval-override-form")
    |> render_change(%{"reason" => "Restore the production database now"})

    assert has_element?(
             lv,
             "#override-approval-reviews",
             "Restore the production database now"
           )

    assert has_element?(lv, "#override-approval-reviews", "linux.uptime")

    assert has_element?(
             lv,
             "#override-approval-reviews [data-override-consequence].text-xs",
             "All other policy and runner checks still apply."
           )

    refute has_element?(
             lv,
             "#override-approval-reviews button[disabled]",
             "Approve with override"
           )

    html = confirm_dialog(lv, "override-approval-reviews", "Approve with override")

    assert html =~ "Approval override recorded. The action was released for dispatch."
    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")

    assert has_element?(
             lv,
             ~s([data-shot="approval-decisions"]),
             "overrode the review requirement"
           )

    assert has_element?(
             lv,
             ~s([data-shot="approval-decisions"]),
             "Restore the production database now"
           )

    assert render(lv) =~ "0 of 3"
    assert render(lv) =~ "review requirement overridden"
    refute has_element?(lv, ~s([data-shot="approval-override"]))

    subject = Fixtures.Subjects.subject_for(owner)
    request_id = request.id

    assert {:ok, %{^request_id => %{override: event_id, final: final_event_id}}} =
             Audit.approval_event_refs([request.id], subject)

    assert final_event_id == event_id

    assert has_element?(
             lv,
             ~s([data-shot="approval-decisions"] a[href="/app/#{account.slug}/audit/#{event_id}"])
           )
  end

  test "a crafted blank override reports the required reason inline", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 2)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    html = render_hook(lv, "override", %{"reason" => "   "})

    assert html =~ "Explain why the required reviews cannot be completed."
    assert has_element?(lv, "#override-reason[aria-invalid=true]")

    assert has_element?(
             lv,
             ~s(#override-reason[aria-describedby="override-reason-error"])
           )

    assert has_element?(lv, "#override-reason-error[role=alert]")
    assert %Approvals.Request{status: :pending} = Repo.reload!(request)
  end

  test "an override reason carrying an invisible formatting character is refused inline", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 2)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    html = render_hook(lv, "override", %{"reason" => "Restore the data­base now"})

    assert html =~ "Remove invisible formatting characters, such as those pasted from chat."
    refute html =~ "Refresh the page to check"
    assert has_element?(lv, "#override-reason-error[role=alert]")
    assert %Approvals.Request{status: :pending} = Repo.reload!(request)
  end

  test "an owner who already voted keeps only the focused override path", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 2)
    subject = Fixtures.Subjects.subject_for(owner)

    assert {:ok, {%Approvals.Request{status: :pending}, :pending}} =
             Approvals.approve_request(request, subject, "first review")

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Your approval is recorded."
    refute has_element?(lv, "#approval-decision-form")

    assert has_element?(
             lv,
             ~s([data-shot="approval-override"] button),
             "Approve with override"
           )

    html = render_hook(lv, "override", %{"reason" => "No second reviewer is available"})

    assert html =~ "overrode the review requirement"
    assert has_element?(lv, ~s([data-shot="approval-decisions"]), "approved")
    assert html =~ "No second reviewer is available"
  end

  test "operators cannot see or craft the override action", %{conn: conn} do
    {_owner_conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 2)

    operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

    operator_conn = log_in_member(build_conn(), operator)
    {:ok, lv, _html} = live(operator_conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(
             lv,
             "#approval-decision-form button[name=decision][value=approve]",
             "Approve"
           )

    refute has_element?(lv, ~s([data-shot="approval-override"]))

    render_hook(lv, "override", %{"reason" => "crafted"})

    assert %Approvals.Request{status: :pending} = Repo.reload!(request)
  end

  test "a self-blocked owner can use the focused override on a one-review request", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, allow_self_approval: false)

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert html =~ "Policy doesn&#39;t allow you to approve your own request"
    assert html =~ "Another approver is needed."

    assert has_element?(
             lv,
             ~s([data-shot="approval-override"] button),
             "Approve with override"
           )
  end

  test "an approved multi-approver request lists every approver in Decisions", %{conn: conn} do
    {conn, owner, account} = register_and_log_in(conn)
    runner = Fixtures.Runners.create_runner(account_id: account.id)
    Fixtures.Catalog.create_action(runner: runner)

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        runner_id: runner.id,
        action_id: "linux.uptime",
        source: "operator",
        reason: "needs review",
        args: %{},
        initiating_membership_id: owner.id,
        pack_ref: Fixtures.Catalog.default_pack_ref(),
        expected_pack_hash: Fixtures.Catalog.default_pack_hash(),
        status: :pending_approval
      })

    {:ok, request} =
      Approvals.create_request(run, "please approve", min_approvals: 2)

    first_membership =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "operator",
        display_name: "Casey Approver"
      )

    second_membership =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "operator",
        display_name: "Riley Reviewer"
      )

    first_subject = Fixtures.Subjects.subject_for(first_membership)
    second_subject = Fixtures.Subjects.subject_for(second_membership)

    assert {:ok, {%Approvals.Request{status: :pending}, :pending}} =
             Approvals.approve_request(request, first_subject, "first")

    assert {:ok, {%Approvals.Request{status: :approved}, %Runs.ActionRun{status: :sent}}} =
             Approvals.approve_request(request, second_subject, "second")

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")

    assert has_element?(
             lv,
             ~s([data-shot="approval-decisions"]),
             "Casey Approver"
           )

    assert has_element?(lv, ~s([data-shot="approval-decisions"]), "Riley Reviewer")
    refute has_element?(lv, ~s([data-shot="approval-verdict"]), "Casey Approver")
  end

  test "an exact request broadcast re-assigns its tally + Decisions live", %{
    conn: conn
  } do
    # The detail page subscribes to the exact request topic on connect. A
    # distinct operator records the first of two votes through the real context,
    # and the open page surfaces the new tally + decider without re-mounting.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    request
    |> Ecto.Changeset.change(min_approvals: 2)
    |> Repo.update!()

    {:ok, lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    # No votes yet — the tally reads 0 of 2 and no decider is named.
    assert html =~ "0 of 2"
    refute html =~ "Casey Approver"
    subscribe_approvals(account)

    approver =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "operator",
        display_name: "Casey Approver"
      )

    {:ok, {%Approvals.Request{status: :pending}, :pending}} =
      Approvals.approve_request(
        request,
        Fixtures.Subjects.subject_for(approver),
        "first"
      )

    assert_approval_broadcast(lv, request)

    # The broadcast reaches the still-open page; it re-assigns request + decisions.
    rendered = render(lv)
    assert rendered =~ "1 of 2"
    assert rendered =~ "Casey Approver"
  end

  test "a pending single-approver request hides the tally and empty Decisions section", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ ~r/Approvals<\/dt>/
    refute html =~ "Decisions</h3>"
  end

  test "a final decision with no recorded Member keeps its note without naming anyone", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)

    request =
      Fixtures.Approvals.create_request(%{
        account_id: account.id,
        status: :approved,
        decision_reason: "Reviewed the final plan."
      })

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")
    refute has_element?(lv, ~s([data-shot="approval-decisions"]), owner.display_name)
    assert has_element?(lv, ~s([data-shot="approval-decisions"]), "Reviewed the final plan.")
    refute has_element?(lv, ~s([data-shot="approval-verdict"]), owner.display_name)
  end

  test "a pruned override receipt never turns its overrider into an approver", %{conn: conn} do
    # Audit retention deletes the `approval.overridden` receipt long before the
    # request row goes anywhere. Without it the page holds the same final
    # columns an ordinary finalization writes — the durable `overridden` marker
    # is the only thing left that tells the two apart, and with no vote rows to
    # show, the overrider must not be printed as the approver.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 3)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    lv
    |> form("#approval-override-form")
    |> render_change(%{"reason" => "Restore the production database now"})

    assert confirm_dialog(lv, "override-approval-reviews", "Approve with override") =~
             "Approval override recorded."

    assert {1, _} = Fixtures.Approvals.prune_override_receipt(request)
    assert Repo.reload!(request).overridden

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")
    refute has_element?(lv, ~s([data-shot="approval-decisions"]))
  end

  test "a pruned override keeps the real votes and never lists its overrider as an approver", %{
    conn: conn
  } do
    # The other half of the pruned-receipt state: votes already recorded stay
    # the vote trail, and the override adds nothing to it.
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner, min_approvals: 3)

    approver =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "operator",
        display_name: "Casey Approver"
      )

    {:ok, {%Approvals.Request{status: :pending}, :pending}} =
      Approvals.approve_request(
        request,
        Fixtures.Subjects.subject_for(approver),
        "first"
      )

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    lv
    |> form("#approval-override-form")
    |> render_change(%{"reason" => "Restore the production database now"})

    assert confirm_dialog(lv, "override-approval-reviews", "Approve with override") =~
             "Approval override recorded."

    assert {1, _} = Fixtures.Approvals.prune_override_receipt(request)
    assert Repo.reload!(request).overridden

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")
    # The recorded vote is still the vote trail; the overrider is not added to it.
    assert has_element?(lv, ~s([data-shot="approval-decisions"]), "Casey Approver")
    refute has_element?(lv, ~s([data-shot="approval-decisions"]), owner.display_name)

    refute has_element?(
             lv,
             ~s([data-shot="approval-decisions"]),
             "overrode the review requirement"
           )
  end

  test "a finalization with unknown provenance is not presented as a vote", %{conn: conn} do
    # Pre-marker history: nothing proves this request was finalized ordinarily
    # rather than released by override, so its final columns stay out of the
    # ledger instead of naming their decider an approver.
    {conn, owner, account} = register_and_log_in(conn)

    request =
      Fixtures.Approvals.create_request(%{
        account_id: account.id,
        status: :approved,
        decided_by_membership_id: owner.id,
        decision_reason: "Reviewed the final plan."
      })

    request |> Ecto.Changeset.change(overridden: nil) |> Repo.update!()
    assert is_nil(Repo.reload!(request).overridden)

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    assert has_element?(lv, ~s([data-shot="approval-verdict"]), "approved")
    refute has_element?(lv, ~s([data-shot="approval-decisions"]))
  end

  test "a soft-deleted target runner leaves readable history without decision authority", %{
    conn: conn
  } do
    {conn, owner, account} = register_and_log_in(conn)
    request = pending_request(account, owner)

    # The freshly-built struct holds context with atom keys; reload so the
    # JSONB round-trips to the string keys the page reads.
    runner_id = Repo.reload!(request).context["runner_id"]

    # Soft-delete the runner — the run stays fetchable, but its runner preload
    # comes back nil (the join excludes tombstoned rows).
    Emisar.Runners.Runner.Query.all()
    |> Emisar.Runners.Runner.Query.by_id(runner_id)
    |> Repo.update_all(set: [deleted_at: DateTime.utc_now()])

    {:ok, lv, _html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")
    assert has_element?(lv, "#approval-access-required")
    assert has_element?(lv, "#approval-decision-form button[value=deny][disabled]")
    refute has_element?(lv, "#approval-decision-form button[value=approve]:not([disabled])")
    assert Repo.reload!(request).status == :pending
  end

  test "a removed requester's exact Member keeps its local historical label", %{conn: conn} do
    {conn, _owner, account} = register_and_log_in(conn)

    requester =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        display_name: "Retired Local Requester"
      )

    request = pending_request(account, requester)
    Fixtures.Memberships.mark_membership_as_deleted(requester)

    {:ok, _lv, html} = live(conn, ~p"/app/#{account}/approvals/#{request.id}")

    refute html =~ requester.email
    assert html =~ "Retired Local Requester"
    assert html =~ "approval-decision-form"
  end
end
