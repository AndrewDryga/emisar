defmodule Emisar.Mailers.TextLayoutTest do
  @moduledoc """
  The plain-text layout contract every transactional email shares: **a paragraph
  is one line.** A mail client re-wraps a long line to the window it has, but it
  can never undo a newline we sent — so a paragraph wrapped in the source breaks
  at a column nobody chose.

  Interpolation is what makes it unfixable by eye: the invitation's opening line
  read `Andrew Dryga invited you to join the` and broke there, 36 characters in,
  because the rendered inviter name is a third of the width of the
  `\#{inviter.full_name || inviter.email}` placeholder the author wrapped around.

  A source-wrapped paragraph always leaves a line that stops mid-sentence, starts
  mid-sentence, or both — which is what this file looks for, over every body we
  actually send. A new email belongs in `bodies/0`; the contract only covers what
  it renders.
  """
  use Emisar.DataCase, async: true
  alias Emisar.Fixtures
  alias Emisar.Mailers.MonthlyReport
  alias Emisar.Mailers.UserNotifier
  alias Emisar.RequestContext
  alias Emisar.Runs

  describe "every transactional email" do
    test "keeps each paragraph on one line" do
      Enum.each(bodies(), fn {email, body} ->
        lines = prose_lines(body)

        assert lines != [], "#{email}: rendered no prose at all"

        Enum.each(lines, fn line ->
          assert line =~ ~r/[.:!?,—]$/,
                 "#{email}: a paragraph is wrapped in the source — this line stops " <>
                   "mid-sentence: #{inspect(line)}"

          assert starts_a_sentence?(line),
                 "#{email}: a paragraph is wrapped in the source — this line starts " <>
                   "mid-sentence: #{inspect(line)}"
        end)
      end)
    end
  end

  # Structure sets its own measure and is not prose: the blank line between
  # blocks, an indented code or `Label:` block, an ALL-CAPS section eyebrow, a
  # line carrying a URL. What remains is a sentence.
  defp prose_lines(body) do
    body
    |> String.split("\n")
    |> Enum.reject(fn line ->
      line == "" or String.starts_with?(line, " ") or line =~ ~r{https?://} or
        String.upcase(line) == line
    end)
  end

  # Our own brand name is the one word that opens a sentence in lower case.
  defp starts_a_sentence?("emisar" <> _rest), do: true

  defp starts_a_sentence?(line) do
    first = String.first(line)
    String.upcase(first) == first
  end

  defp bodies do
    account = Fixtures.Accounts.create_account(name: "Fleet Ops")

    member =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "owner",
        display_name: "Andrew Dryga"
      )

    UserNotifier.deliver_magic_link(member, "tok", "ABC234", request_context(), account)
    magic_link = sent_text_body()

    UserNotifier.deliver_sign_up_code("new-owner@example.com", "tok", "ABC234", request_context())
    sign_up_code = sent_text_body()

    UserNotifier.deliver_mfa_enrollment_code(member, "ABC234", request_context(), account)
    mfa_enrollment = sent_text_body()

    UserNotifier.deliver_oidc_identity_step_up_code(
      member,
      "123456",
      "Okta Workforce",
      request_context(),
      account
    )

    oidc_identity_step_up = sent_text_body()

    billing_contact =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        display_name: "Billing Owner",
        role: "owner"
      )

    UserNotifier.deliver_billing_customer_link_code(
      billing_contact,
      "123456",
      account,
      request_context()
    )

    billing_link_code = sent_text_body()

    UserNotifier.deliver_account_invitation(member, "Andrew Dryga", account, "tok-invite")
    invitation = sent_text_body()

    new_email = "new@example.com"

    context = request_context()
    UserNotifier.deliver_email_change_code(member, "ABC234", new_email, context, account)
    email_change_code = sent_text_body()

    UserNotifier.deliver_new_email_code(member, new_email, "ABC234", context, account)
    new_email_code = sent_text_body()

    UserNotifier.deliver_email_changed_notice(member, new_email, context, account)
    email_changed_notice = sent_text_body()

    expiring_key = %{name: "Claude Code (laptop)", expires_at: ~U[2026-12-07 14:00:00Z]}
    UserNotifier.deliver_api_key_expiry_notice(member, expiring_key, account, nil)
    api_key_expiry_notice = sent_text_body()

    service_account = Fixtures.Memberships.create_service_account(account_id: account.id)
    UserNotifier.deliver_api_key_expiry_notice(member, expiring_key, account, service_account)
    service_account_key_expiry_notice = sent_text_body()

    [
      {"magic link", magic_link},
      {"sign-up code", sign_up_code},
      {"authenticator code", mfa_enrollment},
      {"OIDC identity step-up", oidc_identity_step_up},
      {"staff sign-in code", staff_sign_in_code_body()},
      {"billing link code", billing_link_code},
      {"invitation", invitation},
      {"email change code", email_change_code},
      {"new email code", new_email_code},
      {"email changed notice", email_changed_notice},
      {"agent key expiry notice", api_key_expiry_notice},
      {"service account key expiry notice", service_account_key_expiry_notice},
      {"approval request", approval_request_body(member, account)},
      {"approval request to its requester", approval_request_body(member, account, :requester)},
      {"runbook approval request", runbook_approval_request_body(member, account)},
      {"runbook approval request to its requester",
       runbook_approval_request_body(member, account, :requester)},
      {"approval decision", approval_decision_body(member, account)},
      {"approval update", approval_event_body(member, account)},
      {"monthly report", monthly_report_text(member, account)}
    ]
  end

  defp staff_sign_in_code_body do
    UserNotifier.deliver_staff_sign_in_code(
      Fixtures.Admin.create_staff(),
      "ABC234",
      request_context()
    )

    sent_text_body()
  end

  defp approval_request_body(member, account, audience \\ :approver) do
    subject = Fixtures.Subjects.subject_for(member)
    runner = Fixtures.Runners.create_runner(account_id: account.id, name: "edge-#{audience}")

    persisted =
      Fixtures.Runs.create_run(
        account_id: account.id,
        runner_id: runner.id,
        action_id: "caddy.reload_config",
        args_raw: ~s({"path":"/etc/caddy","token":"secret-value"}),
        sensitive_arg_names: ["token"]
      )

    {:ok, run} = Runs.fetch_run_by_id(persisted.id, subject, preload: [:runner])

    request = %{
      id: "req-id-123",
      reason: "rotate the expiring edge certificate",
      matched_rules: ["high → approve"],
      account: account
    }

    args = Runs.project_authorized_account_args(run, account.id)
    UserNotifier.deliver_approval_request(member, args, request, run, nil, audience: audience)
    sent_text_body()
  end

  defp runbook_approval_request_body(member, account, audience \\ :approver) do
    request = %{
      id: "req-execution-1",
      reason: "apply the reviewed settings",
      account: account,
      context: %{
        "execution_id" => "exec-123",
        "runbook" => %{"title" => "Database maintenance"},
        "plan" => %{
          "total_items" => 1,
          "stages" => [
            %{
              "id" => "apply",
              "title" => "Apply database change",
              "items" => [
                %{
                  "action" => "postgres.config_validate",
                  "runner_ref" => "db-01",
                  "pack_ref" => "postgres@1.4.2/sha256:" <> String.duplicate("a", 64),
                  "risk" => "medium",
                  "args" => %{"token" => "[REDACTED]"}
                }
              ]
            }
          ]
        }
      }
    }

    UserNotifier.deliver_runbook_execution_approval_request(member, request, nil,
      audience: audience
    )

    sent_text_body()
  end

  defp approval_decision_body(member, account) do
    request = %{
      id: "req-decided-1",
      status: :approved,
      reason: "rotate the expiring edge certificate",
      decision_reason: "confirmed with the on-call",
      account: account,
      context: %{"action_id" => "caddy.reload_config"}
    }

    UserNotifier.deliver_approval_decision(member, request)
    sent_text_body()
  end

  defp approval_event_body(member, account) do
    request = %{
      id: "req-event-1",
      min_approvals: 2,
      account: account,
      context: %{"action_id" => "caddy.reload_config"}
    }

    UserNotifier.deliver_approval_event(member, request, %{
      id: "decision-1",
      kind: :vote,
      approved_count: 1,
      actor_label: "Avery Operator",
      occurred_at: ~U[2026-08-25 12:30:00Z],
      reason: "Reviewed with the on-call"
    })

    sent_text_body()
  end

  defp monthly_report_text(member, account) do
    report = %{
      period_start: ~U[2026-07-01 00:00:00Z],
      period_end: ~U[2026-08-01 00:00:00Z],
      runs: %{
        total: 18,
        success: 17,
        failed: 1,
        denied: 0,
        cancelled: 0,
        dispatched: 18,
        distinct_runners: 1
      },
      approvals: %{
        requested: 4,
        approved: 3,
        denied: 1,
        expired: 0,
        cancelled: 0,
        pending: 0,
        waiting_now: 1
      },
      runners: 1,
      team_size: 2
    }

    MonthlyReport.render(member, account, report, "http://localhost/unsubscribe/token").text
  end

  defp request_context do
    %RequestContext{
      ip_address: "203.0.113.7",
      user_agent:
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " <>
          "(KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36"
    }
  end

  defp sent_text_body do
    assert_received {:email, email}
    email.text_body
  end
end
