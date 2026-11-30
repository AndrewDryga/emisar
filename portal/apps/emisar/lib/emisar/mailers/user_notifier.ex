defmodule Emisar.Mailers.UserNotifier do
  @moduledoc """
  Transactional emails for account lifecycle, sign-in, profile security,
  invitations, and approvals. Short messages share the multipart frame in
  `Emisar.Mailers.Transactional`; the monthly report keeps its purpose-built
  renderer.

  **A paragraph is one line.** A mail client re-wraps a long line to its own
  window, but it can never undo a newline we sent, and an interpolated name or
  URL changes a line's rendered length — so a source-wrapped paragraph breaks
  at an arbitrary column on the recipient's screen. Newlines here are structure
  only: a blank line between blocks, a code or URL alone on its line, and
  indented `Label:` value blocks. `Emisar.Mailers.TextLayoutTest` holds the line.
  """
  import Swoosh.Email
  alias Emisar.Accounts
  alias Emisar.Admin
  alias Emisar.Crypto
  alias Emisar.Mail
  alias Emisar.Mailer
  alias Emisar.Mailers.MonthlyReport
  alias Emisar.Mailers.Transactional
  alias Emisar.PublicUrl
  alias Emisar.RequestContext
  alias Emisar.Runs
  require Logger

  # Resolved at call-time (not compile-time) so `runtime.exs` env-var
  # overrides take effect without a recompile. Falls back to the
  # `config.exs` defaults for fork / dev environments.
  defp from do
    {Application.get_env(:emisar, :mailer_from_name, "emisar"),
     Application.get_env(:emisar, :mailer_from_email, "no-reply@emisar.dev")}
  end

  @doc """
  The emailed half of a workspace sign-in, or of accepting an invitation to it:
  the code to type and a link carrying it. Either finishes only in the browser
  that asked, which holds the other half. Names the workspace in the body; its
  name stays out of the subject and preview, since a workspace owner typed it.
  """
  def deliver_magic_link(
        %Accounts.Membership{} = membership,
        token_id,
        secret,
        %RequestContext{} = context,
        %Accounts.Account{} = account
      ) do
    url = PublicUrl.url("/sign_in/magic/#{token_id}/#{secret}")

    deliver_transactional(
      membership,
      "Your emisar sign-in code",
      "Your one-time sign-in code expires in 15 minutes.",
      [
        account_instruction(
          "Use this code to sign in to emisar.",
          "Use this code to sign in to ",
          account,
          "."
        ),
        {:code, secret},
        {:paragraph,
         "Enter the code in the browser where you asked to sign in. It works once, only in that browser, and expires in 15 minutes."},
        {:paragraph, "If you didn't ask to sign in, ignore this email."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ],
      {"Sign in", url}
    )
  end

  @doc """
  The emailed half of a sign-up. Nobody has proved this address yet, so the
  email greets the address itself and carries nothing the requester typed — not
  their name and not the workspace name.
  """
  def deliver_sign_up_code(email, token_id, secret, %RequestContext{} = context)
      when is_binary(email) do
    url = PublicUrl.url("/sign_in/magic/#{token_id}/#{secret}")

    deliver_transactional(
      email,
      "Your emisar sign-up code",
      "Your one-time code to create an emisar workspace expires in 15 minutes.",
      [
        {:paragraph, "Use this code to finish creating your emisar workspace."},
        {:code, secret},
        {:paragraph,
         "Enter the code in the browser where you signed up. It works once, only in that browser, and expires in 15 minutes."},
        {:paragraph, "If you didn't sign up for emisar, ignore this email."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ],
      {"Create workspace", url}
    )
  end

  @doc """
  The emailed half of a staff sign-in. Code only, no link: a staff sign-in
  finishes in the browser that asked, together with the authenticator code.
  """
  def deliver_staff_sign_in_code(
        %Admin.Staff{} = staff,
        code,
        context \\ %RequestContext{}
      ) do
    deliver_transactional(
      staff,
      "Your emisar staff sign-in code",
      "Your staff sign-in code expires in 15 minutes.",
      [
        {:paragraph, "Use this code to sign in to the emisar staff console."},
        {:code, code},
        {:paragraph,
         "Enter this code in the browser where you asked to sign in, together with the code from your authenticator app. It works once, only in that browser, and expires in 15 minutes."},
        {:paragraph, "If you didn't ask to sign in, ignore this email. Do not share the code."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  @doc """
  The code that lets a workspace bill to the Paddle account its billing email
  already has. Whoever asked may not control this mailbox, and they typed the
  workspace name, so the name stays out of the subject and preview.
  """
  def deliver_billing_customer_link_code(
        %Accounts.Membership{} = contact,
        code,
        %Accounts.Account{} = account,
        %RequestContext{} = context
      ) do
    deliver_transactional(
      contact,
      "Confirm billing to your Paddle account",
      "A workspace on emisar asked to bill to your Paddle account. The code expires in 15 minutes.",
      [
        account_instruction(
          "A workspace on emisar asked to bill its subscription to the Paddle account for this email address.",
          "The workspace ",
          account,
          " on emisar asked to bill its subscription to the Paddle account for this email address."
        ),
        {:code, code},
        {:paragraph,
         "Give this code to that workspace only if you agree. Its invoices and receipts will then come to this address. The workspace cannot see or change your other subscriptions."},
        {:paragraph,
         "This code works once and expires in 15 minutes. If you didn't expect this, ignore the email and nothing changes."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  # A small, human "who/when/where" block so the recipient can tell their own
  # sign-in from a stranger's. Time is always present; IP and a parsed
  # device summary are shown only when the request carried them. `Label:` keys
  # are the same label/value grammar the approval emails use (the `:pre` block
  # adds the two-space indent), and the block is short enough to survive a
  # `<pre>` on a phone.
  defp request_details(%RequestContext{} = context) do
    [
      {"Time", Calendar.strftime(DateTime.utc_now(), "%-d %b %Y at %H:%M UTC")},
      {"From", present(context.ip_address)},
      {"Device", device_summary(context.user_agent)}
    ]
    |> Enum.reject(fn {_label, value} -> is_nil(value) end)
    |> Enum.map_join("\n", fn {label, value} ->
      "#{String.pad_trailing("#{label}:", 8)}#{value}"
    end)
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_), do: nil

  # Best-effort "Chrome on macOS" from a User-Agent — friendlier than the raw
  # string, and omitted entirely (nil) when we can't read either half. Order
  # matters: Edge/Opera UAs also contain "Chrome", and Chrome's contains "Safari".
  defp device_summary(ua) when is_binary(ua) and ua != "" do
    browser =
      cond do
        String.contains?(ua, "Edg/") -> "Edge"
        String.contains?(ua, "OPR/") or String.contains?(ua, "Opera") -> "Opera"
        String.contains?(ua, "Firefox/") -> "Firefox"
        String.contains?(ua, "Chrome/") -> "Chrome"
        String.contains?(ua, "Safari/") -> "Safari"
        true -> nil
      end

    os =
      cond do
        String.contains?(ua, "iPhone") -> "iOS"
        String.contains?(ua, "iPad") -> "iPadOS"
        String.contains?(ua, "Android") -> "Android"
        String.contains?(ua, "Mac OS X") or String.contains?(ua, "Macintosh") -> "macOS"
        String.contains?(ua, "Windows") -> "Windows"
        String.contains?(ua, "Linux") -> "Linux"
        true -> nil
      end

    case {browser, os} do
      {nil, nil} -> nil
      {browser, nil} -> browser
      {nil, os} -> os
      {browser, os} -> "#{browser} on #{os}"
    end
  end

  defp device_summary(_), do: nil

  @doc """
  The current-inbox code a workspace administrator types before verifying an
  SSO connection by signing in through it. Goes to the Member's own address.
  """
  def deliver_oidc_identity_step_up_code(
        %Accounts.Membership{} = membership,
        code,
        provider_name,
        %RequestContext{} = context,
        account
      )
      when is_binary(provider_name) do
    provider_name = one_line(provider_name)
    action = "test #{provider_name} sign-in"

    deliver_transactional(
      membership,
      "Confirm testing #{provider_name}",
      "Use this code within 15 minutes to #{action}.",
      [
        account_instruction(
          "Use this code to #{action} in emisar.",
          "Use this code to #{action} in ",
          account,
          "."
        ),
        {:code, code},
        {:paragraph, "This code works once and expires in 15 minutes."},
        {:paragraph,
         "If you didn't request this, ignore the email. Your sign-in methods will not change."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  @doc """
  The current-inbox code a Member types before adding an authenticator to its
  sign-in. Goes to the Member's own address.
  """
  def deliver_mfa_enrollment_code(
        %Accounts.Membership{} = membership,
        code,
        %RequestContext{} = context,
        account
      ) do
    deliver_transactional(
      membership,
      "Confirm authenticator setup",
      "Use this code within 15 minutes to continue adding an authenticator.",
      [
        account_instruction(
          "Use this code to add an authenticator to your emisar sign-in.",
          "Use this code to add an authenticator to your emisar sign-in to ",
          account,
          "."
        ),
        {:code, code},
        {:paragraph, "This code works once and expires in 15 minutes."},
        {:paragraph,
         "If you didn't start this setup, ignore the email. Your authenticator settings will not change."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  @doc """
  The current-inbox code a Member types before changing its sign-in email. Goes
  to the Member's current address and names the address it asked for.
  """
  def deliver_email_change_code(
        %Accounts.Membership{} = membership,
        code,
        new_email,
        %RequestContext{} = context,
        account
      ) do
    deliver_transactional(
      membership,
      "Confirm your sign-in email change",
      "Use this code within 15 minutes to continue changing your sign-in email.",
      [
        account_instruction(
          "Use this code to continue changing your emisar sign-in email.",
          "Use this code to change your emisar sign-in email for ",
          account,
          "."
        ),
        {:code, code},
        {:emphasis, "New sign-in email: ", one_line(new_email), "."},
        {:paragraph, "This code works once and expires in 15 minutes."},
        {:paragraph,
         "If you didn't request this change, ignore the email. Your sign-in email will stay the same."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  @doc """
  The code that proves the new inbox of an email change. Goes to the new
  address; the browser that asked holds the other half.
  """
  def deliver_new_email_code(
        %Accounts.Membership{} = membership,
        new_email,
        code,
        %RequestContext{} = context,
        account
      ) do
    deliver_transactional(
      %{membership | email: new_email},
      "Confirm your new sign-in email",
      "Use this code within 15 minutes to confirm your new sign-in email.",
      [
        account_instruction(
          "Finish changing your emisar sign-in email.",
          "Finish changing your emisar sign-in email for ",
          account,
          "."
        ),
        {:emphasis, "New sign-in email: ", one_line(new_email), "."},
        {:code, code},
        {:paragraph,
         "Enter this 6-character code in the browser where you requested the change. It works once and expires in 15 minutes. Your sign-in email has not changed yet."},
        {:paragraph,
         "If you didn't request this change, ignore this email. Do not share the code."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  @doc """
  Tells a Member's old address that its sign-in email changed, so a change its
  owner didn't make gets noticed.
  """
  def deliver_email_changed_notice(
        %Accounts.Membership{} = previous,
        new_email,
        %RequestContext{} = context,
        account
      ) do
    deliver_transactional(
      previous,
      "Your sign-in email changed",
      "Your emisar sign-in email changed to #{one_line(new_email)}.",
      [
        account_instruction(
          "Your emisar sign-in email changed.",
          "Your emisar sign-in email for ",
          account,
          " changed."
        ),
        {:emphasis, "New sign-in email: ", one_line(new_email), "."},
        {:paragraph,
         "Sign-in codes now go to the new address, and this one no longer signs you in."},
        {:paragraph,
         "If you didn't make this change, contact your workspace administrator right away."},
        {:section, "Request details"},
        {:pre, request_details(context)}
      ]
    )
  end

  @doc """
  Notifies an approver that a run is waiting on their decision, or, with
  `audience: :requester`, tells the run's requester that it is waiting for
  approval. The link lands on the approval detail page; the recipient must be
  signed in to act (MFA-enforced accounts: same flow as direct nav).

  The body surfaces enough context — action, runner *name* (not the
  opaque id), the operator's reason, the matched policy rules, and a
  preview of the arguments — that an experienced operator can decide
  from their inbox without context-switching into the app.

  The recipient is the already-authorized account-owned membership; arguments
  arrive as the domain's redacted projection, never raw payload or a synthesized
  browser Subject.
  """
  def deliver_approval_request(
        %Accounts.Membership{} = recipient,
        args_projection,
        %{} = request,
        %Runs.ActionRun{} = run,
        requester_name \\ nil,
        opts \\ []
      ) do
    url = approval_url(request)
    quorum = request_quorum(request)
    label = one_line(run.action_id)
    copy = approval_request_copy(Keyword.get(opts, :audience, :approver), "action")

    facts =
      [
        {"Workspace", account_fact(request.account)},
        {"Action", label},
        {"Runner", runner_email_label(run)},
        {"Requested by", one_line(requester_name || "Workspace member")},
        {"Channel", run_source_label(run.source)},
        {"Requested", format_datetime(Map.get(request, :requested_at))},
        {"Expires", format_datetime(Map.get(request, :expires_at))},
        {"Approvals", "0 of #{quorum}"},
        {"Requester can approve", requester_approval_label(request)},
        {"Why approval is needed",
         one_line(Map.get(run, :policy_reason) || "No reason recorded")},
        {"Matched rules", format_matched_rules(run)}
      ]
      |> present_facts()

    blocks =
      [
        copy.status,
        {:facts, facts}
      ]
      |> add_quoted_block("Request reason", Map.get(request, :reason))
      |> add_quoted_block("Evidence", Map.get(request, :evidence))
      |> add_quoted_block("Expected result", Map.get(request, :expected))
      |> Kernel.++([
        {:section, "Redacted arguments"},
        {:pre, format_args_for_email(args_projection)}
      ])

    deliver_transactional(
      recipient,
      approval_subject(request, label),
      "#{copy.preview} · 0 of #{quorum} approvals received.",
      blocks,
      {copy.cta, url},
      headers: approval_thread_headers(:requested, request, recipient)
    )
  end

  # The approver is asked to decide; the requester is told their run is waiting.
  defp approval_request_copy(:approver, noun),
    do: %{
      status: {:status, "This #{noun} ", "needs your approval", ".", :warning},
      preview: "Needs approval",
      cta: "Review approval"
    }

  defp approval_request_copy(:requester, noun),
    do: %{
      status: {:status, "Your #{noun} ", "is waiting for approval", ".", :warning},
      preview: "Waiting for approval",
      cta: "View request"
    }

  @runbook_email_item_limit 12

  @doc """
  Notifies an approver about a whole runbook execution without assuming an
  ActionRun exists, or, with `audience: :requester`, tells its requester that it
  is waiting. The request context is the frozen, already-redacted plan.
  """
  def deliver_runbook_execution_approval_request(
        %Accounts.Membership{} = recipient,
        %{} = request,
        requester_name \\ nil,
        opts \\ []
      ) do
    plan = request.context["plan"] || %{}
    title = runbook_approval_title(request)
    stages = plan["stages"] || []
    total = plan["total_items"] || Enum.sum(Enum.map(stages, &length(&1["items"] || [])))
    quorum = request_quorum(request)
    copy = approval_request_copy(Keyword.get(opts, :audience, :approver), "runbook")

    blocks =
      [
        copy.status,
        {:facts,
         present_facts([
           {"Workspace", account_fact(request.account)},
           {"Runbook", one_line(title)},
           {"Requested by", one_line(requester_name || "Workspace member")},
           {"Stages", Integer.to_string(length(stages))},
           {"Actions", Integer.to_string(total)},
           {"Requested", format_datetime(Map.get(request, :requested_at))},
           {"Expires", format_datetime(Map.get(request, :expires_at))},
           {"Approvals", "0 of #{quorum}"},
           {"Requester can approve", requester_approval_label(request)}
         ])}
      ]
      |> add_quoted_block("Request reason", Map.get(request, :reason))
      |> Kernel.++([{:section, "Frozen execution plan"}, {:pre, format_execution_items(stages)}])

    deliver_transactional(
      recipient,
      approval_subject(request, title),
      "#{copy.preview} · 0 of #{quorum} approvals received.",
      blocks,
      {copy.cta, approval_url(request)},
      headers: approval_thread_headers(:requested, request, recipient)
    )
  end

  @doc "Sends a self-contained approval lifecycle update in the recipient's request thread."
  def deliver_approval_event(
        %Accounts.Membership{} = approver,
        %{} = request,
        %{} = event
      ) do
    quorum = request_quorum(request)
    count = Map.get(event, :approved_count, 0)
    {preview, lead} = approval_event_copy(event, count, quorum)

    facts =
      [
        {"Workspace", account_fact(request.account)},
        {"Request", one_line(approval_decision_label(request))},
        {"Approvals", "#{count} of #{quorum}"},
        {"Updated by", one_line(Map.get(event, :actor_label))},
        {"Updated", format_datetime(Map.get(event, :occurred_at))}
      ]
      |> present_facts()

    blocks =
      [
        lead,
        {:facts, facts}
      ]
      |> add_quoted_block("Decision note", Map.get(event, :reason))

    deliver_transactional(
      approver,
      approval_subject(request, approval_decision_label(request)),
      preview,
      blocks,
      {"View current status", approval_url(request)},
      headers: approval_thread_headers(event, request, approver)
    )
  end

  @doc """
  Tells the operator who asked for a gated run how it was decided — approved,
  denied, or expired with nobody deciding.

  Deliberately carries no argument values. The approval page behind the link is
  the one surface that shows them, redacted and behind a sign-in; an email is
  forwarded, archived, and indexed, so a copy of the arguments here would put
  them somewhere the redaction rules can never reach.
  """
  def deliver_approval_decision(
        %Accounts.Membership{} = requester,
        %{} = request,
        approved_count \\ 0,
        event_kind \\ nil,
        actor_label \\ nil
      ) do
    label = approval_decision_label(request)
    quorum = request_quorum(request)

    {preview, lead} =
      requester_decision_copy(request.status, approved_count, quorum, event_kind, actor_label)

    blocks =
      [
        lead,
        {:facts,
         present_facts([
           {"Workspace", account_fact(request.account)},
           {"Request", one_line(label)},
           {"Approvals", "#{approved_count} of #{quorum}"}
         ])}
      ]
      |> add_quoted_block("Request reason", Map.get(request, :reason))
      |> add_quoted_block("Decision note", Map.get(request, :decision_reason))

    deliver_transactional(
      requester,
      approval_subject(request, label),
      preview,
      blocks,
      {"View approval", approval_url(request)},
      secondary_action: approved_target_action(request),
      headers: approval_thread_headers(%{kind: event_kind || request.status}, request, requester)
    )
  end

  defp runbook_approval_title(%{context: %{"execution_kind" => "draft_test"} = context}) do
    "Draft test · #{get_in(context, ["runbook", "title"]) || "runbook"}"
  end

  defp runbook_approval_title(request),
    do: get_in(request.context, ["runbook", "title"]) || "runbook execution"

  defp approval_decision_label(%{
         context: %{
           "execution_kind" => "draft_test",
           "runbook" => %{"title" => title}
         }
       })
       when is_binary(title),
       do: "Draft test · #{title}"

  defp approval_decision_label(%{context: %{"runbook" => %{"title" => title}}})
       when is_binary(title),
       do: title

  defp approval_decision_label(%{context: %{"action_id" => action_id}})
       when is_binary(action_id),
       do: action_id

  defp approval_decision_label(_request), do: "a gated run"

  defp runner_email_label(%{runner: %{name: name}}) when is_binary(name) and name != "",
    do: name

  defp runner_email_label(%{runner_id: id}) when is_binary(id),
    do: "id #{String.slice(id, 0, 8)}…"

  defp runner_email_label(_), do: "(unknown runner)"

  defp format_matched_rules(%{matched_rules: rules}) when is_list(rules) and rules != [],
    do: Enum.map_join(rules, ", ", &one_line/1)

  defp format_matched_rules(_), do: nil

  # Pretty-printed args for the `:pre` block, which adds the indent. Approvers
  # reading on a phone get a readable preview; a long-tail of huge args still produces tidy
  # output because Jason's pretty-print already wraps reasonably. A run whose
  # stored payload won't project says so rather than guessing at content — the
  # approval page is the fallback, and a mail can't ask for a second opinion.
  defp format_args_for_email(projection) do
    case projection do
      {:ok, args} when map_size(args) > 0 -> Jason.encode!(args, pretty: true)
      {:ok, _empty} -> "(none)"
      {:error, _reason} -> "(unavailable)"
    end
  end

  defp format_execution_items([]), do: "(no items)"

  defp format_execution_items(stages) when is_list(stages) do
    items =
      Enum.flat_map(stages, fn stage ->
        Enum.map(stage["items"] || [], &{stage["title"] || stage["id"] || "Stage", &1})
      end)

    shown = Enum.take(items, @runbook_email_item_limit)

    lines =
      Enum.map_join(shown, "\n", fn {stage, item} ->
        action = item["action"] || "(unknown action)"
        runner = item["runner_ref"] || "(unknown runner)"
        risk = item["risk"] || "unknown"
        args = Jason.encode!(item["args"] || %{})

        "• #{one_line(stage)}: #{one_line(action)} on #{one_line(runner)}\n  Risk: #{one_line(risk)}\n  Redacted arguments: #{args}"
      end)

    remaining = length(items) - length(shown)

    if remaining > 0 do
      lines <> "\n• … and #{remaining} more #{if remaining == 1, do: "item", else: "items"}"
    else
      lines
    end
  end

  def deliver_account_invitation(
        %Accounts.Membership{} = membership,
        inviter_name,
        account,
        token
      ) do
    url = PublicUrl.url("/accept_invitation/#{token}")
    inviter_name = one_line(inviter_name)
    account_name = one_line(account.name)

    # The subject and preview are the inbox-visible lines, and both names are
    # whatever the inviting workspace typed, so neither goes there: an owner of
    # a throwaway workspace must not get to write our sender's subject line.
    # The names stay in the body, where they read as facts about the invitation.
    deliver_transactional(
      membership,
      "You've been invited to a workspace on emisar",
      "An invitation to join a workspace on emisar. It expires in 7 days.",
      [
        {:paragraph, "#{inviter_name} invited you to join #{account_name} on emisar."},
        {:facts,
         [
           {"Workspace", account_fact(account)},
           {"Role", Emisar.Auth.role_label(membership.role)},
           {"Runner access", invitation_runner_access(membership)},
           {"Pack access", invitation_pack_access(membership)},
           {"Invitation expires", invitation_expiry(membership)}
         ]},
        {:paragraph,
         "If you weren't expecting this invitation, ignore it. You will not join the workspace unless you accept."}
      ],
      {"Accept invitation", url}
    )
  end

  defp invitation_runner_access(%{runner_access_mode: :all}), do: "All runners"
  defp invitation_runner_access(%{runner_access_mode: :restricted}), do: "Selected runners"
  defp invitation_runner_access(_membership), do: "No runners"

  defp invitation_pack_access(%{pack_access_mode: :all}), do: "All packs"

  defp invitation_pack_access(%{pack_access_mode: :restricted, pack_scope_pack_ids: []}),
    do: "No packs"

  defp invitation_pack_access(%{pack_access_mode: :restricted}), do: "Selected packs"
  defp invitation_pack_access(_membership), do: "No packs"

  defp invitation_expiry(%{inserted_at: %DateTime{} = inserted_at}) do
    inserted_at |> DateTime.add(7, :day) |> format_datetime()
  end

  defp invitation_expiry(_membership), do: "7 days after it was sent"

  defp approval_url(request),
    do: PublicUrl.url("/app/#{request.account.slug}/approvals/#{request.id}")

  defp approval_subject(request, label) do
    # UUIDv7 prefixes repeat for nearby requests. Keep the full identity even
    # when the descriptive part needs truncation, so unrelated mail cannot merge.
    suffix = " · #{request.id}"

    "Approval · #{one_line(label)}"
    |> String.slice(0, 180 - String.length(suffix))
    |> Kernel.<>(suffix)
  end

  defp account_name(%{name: name}) when is_binary(name), do: one_line(name)
  defp account_name(%{slug: slug}) when is_binary(slug), do: one_line(slug)
  defp account_name(_account), do: "Account"

  defp account_fact(%{slug: slug} = account) when is_binary(slug) do
    {:link, account_name(account), PublicUrl.url("/app/#{slug}")}
  end

  defp account_fact(account), do: account_name(account)

  defp account_instruction(_fallback, before, %{slug: slug} = account, suffix)
       when is_binary(slug) do
    {:link_paragraph, before, account_name(account), PublicUrl.url("/app/#{slug}"), suffix}
  end

  defp account_instruction(fallback, _before, _account, _suffix), do: {:paragraph, fallback}

  defp approved_target_action(%{
         status: :approved,
         run_id: run_id,
         account: %{slug: slug}
       })
       when is_binary(run_id) and is_binary(slug),
       do: {"View run", PublicUrl.url("/app/#{slug}/runs/#{run_id}")}

  defp approved_target_action(%{
         status: :approved,
         runbook_execution_id: execution_id,
         account: %{slug: slug},
         context: %{"runbook" => %{"id" => runbook_id}}
       })
       when is_binary(execution_id) and is_binary(runbook_id) and is_binary(slug) do
    {"View run", PublicUrl.url("/app/#{slug}/runbooks/#{runbook_id}/runs/#{execution_id}")}
  end

  defp approved_target_action(_request), do: nil

  defp approval_thread_headers(:requested, request, %Accounts.Membership{} = recipient) do
    [
      {"Message-ID", approval_root_message_id(request, recipient)},
      {"X-PM-KeepID", "true"}
    ]
  end

  defp approval_thread_headers(event, request, %Accounts.Membership{} = recipient)
       when is_map(event) do
    root = approval_root_message_id(request, recipient)
    event_id = Map.get(event, :id) || Map.get(event, :decision_id) || request.id
    kind = event |> Map.fetch!(:kind) |> Atom.to_string()

    [
      {"Message-ID", "<approval.#{kind}.#{request.id}.#{event_id}.#{recipient.id}@emisar.dev>"},
      {"In-Reply-To", root},
      {"References", root},
      {"X-PM-KeepID", "true"}
    ]
  end

  # Every part is first-party and header-safe by construction: request, event,
  # and recipient ids are UUIDs; the kind is a matched approval lifecycle atom.
  defp approval_root_message_id(request, %Accounts.Membership{} = recipient) do
    "<approval.request.#{request.id}.#{recipient.id}@emisar.dev>"
  end

  defp request_quorum(%{min_approvals: value}) when is_integer(value) and value > 0, do: value
  defp request_quorum(_request), do: 1

  defp requester_approval_label(%{allow_self_approval: false}), do: "No"
  defp requester_approval_label(%{allow_self_approval: true}), do: "Yes"
  defp requester_approval_label(_request), do: nil

  # The console's labels (EmisarWeb.TimeHelpers.format_source/1).
  defp run_source_label(:mcp), do: "AI agent"
  defp run_source_label(:runbook), do: "Runbook"
  defp run_source_label(:operator), do: "Operator"
  defp run_source_label(_source), do: "Operator"

  defp approval_event_copy(%{kind: :vote} = event, count, quorum) do
    actor = one_line(Map.get(event, :actor_label) || "An approver")

    {
      "#{actor} approved · #{count} of #{quorum} approvals received.",
      {:status, "#{actor} ", "approved",
       " this request. #{count} of #{quorum} approvals received.", :success}
    }
  end

  defp approval_event_copy(%{kind: :approved}, count, quorum) do
    {
      "Approved · #{count} of #{quorum} approvals received.",
      {:status, "This approval request was ", "approved",
       " with #{count} of #{quorum} approvals.", :success}
    }
  end

  defp approval_event_copy(%{kind: :denied} = event, count, quorum) do
    actor = one_line(Map.get(event, :actor_label) || "An approver")

    {
      "#{actor} denied the request.",
      {:status, "This approval request was ", "denied",
       " by #{actor} with #{count} of #{quorum} approvals.", :danger}
    }
  end

  defp approval_event_copy(%{kind: :expired}, count, quorum) do
    {
      "Approval expired · #{count} of #{quorum} approvals received.",
      {:status, "This approval request ", "expired", " with #{count} of #{quorum} approvals.",
       :warning}
    }
  end

  defp approval_event_copy(%{kind: :cancelled}, count, quorum) do
    {
      "Approval cancelled · #{count} of #{quorum} approvals received.",
      {:status, "This approval request was ", "cancelled",
       " with #{count} of #{quorum} approvals.", :warning}
    }
  end

  defp approval_event_copy(%{kind: :overridden} = event, count, quorum) do
    actor = one_line(Map.get(event, :actor_label) || "An owner or admin")

    {
      "#{actor} approved the request using an override.",
      {:status, "#{actor} ", "approved",
       " the request using an override after #{count} of #{quorum} approvals.", :warning}
    }
  end

  defp requester_decision_copy(:approved, count, quorum, :overridden, _actor_label) do
    {
      "An owner or admin approved your request using an override.",
      {:status, "Your approval request was ", "approved",
       " using an override after #{count} of #{quorum} approvals.", :warning}
    }
  end

  defp requester_decision_copy(:approved, count, quorum, _event_kind, _actor_label) do
    {
      "Your approval request was approved.",
      {:status, "Your approval request was ", "approved",
       " with #{count} of #{quorum} approvals.", :success}
    }
  end

  defp requester_decision_copy(:denied, count, quorum, _event_kind, actor_label) do
    actor = one_line(actor_label || "An approver")

    {
      "#{actor} denied your approval request.",
      {:status, "Your approval request was ", "denied",
       " by #{actor} with #{count} of #{quorum} approvals.", :danger}
    }
  end

  defp requester_decision_copy(:expired, count, quorum, _event_kind, _actor_label) do
    {
      "Your approval request expired.",
      {:status, "Your approval request ", "expired", " with #{count} of #{quorum} approvals.",
       :warning}
    }
  end

  defp requester_decision_copy(:cancelled, count, quorum, _event_kind, _actor_label) do
    {
      "Your approval request was cancelled.",
      {:status, "Your approval request was ", "cancelled",
       " with #{count} of #{quorum} approvals.", :warning}
    }
  end

  defp add_quoted_block(blocks, _title, nil), do: blocks
  defp add_quoted_block(blocks, _title, ""), do: blocks

  defp add_quoted_block(blocks, title, value) when is_binary(value) do
    blocks ++ [{:section, title}, {:pre, quoted(value)}]
  end

  defp quoted(value) do
    value
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u, "")
    |> String.slice(0, 4_000)
  end

  defp present_facts(facts) do
    facts
    |> Enum.reject(fn {_label, value} -> is_nil(value) or value == "" end)
    |> Enum.map(fn {label, value} -> {one_line(label), present_fact_value(value)} end)
  end

  defp present_fact_value({:link, label, url}),
    do: {:link, one_line(label), one_line(url)}

  defp present_fact_value(value), do: one_line(value)

  defp format_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%-d %b %Y at %H:%M UTC")

  defp format_datetime(_datetime), do: nil

  defp one_line(nil), do: nil

  # Bidirectional controls carry no text; in a name a workspace typed they could
  # reorder the sentence around it.
  defp one_line(value) do
    value
    |> to_string()
    |> String.replace(~r/[\x{061C}\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, "")
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, 240)
  end

  @doc """
  Warns the person accountable for an MCP agent key that its access ends soon.
  A key's expiry is final — rotation replaces the secret, never the date — so
  the only way to keep the agent connected is a new key. A member's own key is
  replaced from the account's AI agents page; a key that acts as a service
  account (`service_account` is that Member) from that service account's
  new-key page, so the replacement keeps its access and attribution. The key name
  was typed by an operator or reported by a client, so it stays out of the
  subject.
  """
  def deliver_api_key_expiry_notice(
        %Accounts.Membership{} = recipient,
        %{name: name, expires_at: %DateTime{} = expires_at},
        %{slug: slug} = account,
        service_account
      ) do
    expires = format_datetime(expires_at)
    day = Calendar.strftime(expires_at, "%-d %b %Y")
    {replace, action} = expiry_replacement(slug, service_account)

    deliver_transactional(
      recipient,
      "An agent key expires on #{day}",
      "Create a new key before #{day} to keep the agent connected.",
      [
        {:status, "An agent key ", "expires on #{expires}",
         ". After that, the agent using it can't reach emisar.", :warning},
        {:facts,
         present_facts([
           {"Workspace", account_fact(account)},
           {"Agent key", one_line(name)},
           {"Service account", service_account_name(service_account)},
           {"Expires", expires}
         ])},
        {:paragraph, "Rotation doesn't extend a key. " <> replace}
      ],
      action
    )
  end

  defp expiry_replacement(slug, nil) do
    {"To keep the agent connected, create a new key in AI agents and put it in the agent's settings before then.",
     {"Open AI agents", PublicUrl.url("/app/#{slug}/agents")}}
  end

  defp expiry_replacement(slug, %Accounts.Membership{id: id}) do
    {"To keep the app connected, create a new key for this service account and put it in the app's settings before then.",
     {"Create a new key", PublicUrl.url("/app/#{slug}/settings/service-accounts/#{id}/keys/new")}}
  end

  defp service_account_name(nil), do: nil

  defp service_account_name(%Accounts.Membership{} = service_account),
    do: one_line(Accounts.member_display_name(service_account))

  @doc """
  Monthly account-health value report — a plain, honest summary of the prior
  calendar month: runs executed, approvals that gated risky work, and current
  posture, with deep links back into the console. The report job only calls this
  for accounts with real usage in the window, so there's no empty "you did
  nothing" copy to write. `Emisar.Mailers.MonthlyReport` renders both bodies.
  """
  def deliver_monthly_account_report(%Accounts.Membership{} = recipient, account, report) do
    unsubscribe_url =
      PublicUrl.url(
        "/unsubscribe/monthly-report/#{Crypto.monthly_report_unsubscribe_token(account.id)}"
      )

    rendered = MonthlyReport.render(recipient, account, report, unsubscribe_url)

    deliver(recipient.email, rendered.subject, rendered.text, rendered.html, [
      {"List-Unsubscribe", "<#{unsubscribe_url}>"},
      {"List-Unsubscribe-Post", "List-Unsubscribe=One-Click"}
    ])
  end

  defp deliver_transactional(recipient, subject, preview, blocks),
    do: deliver_transactional(recipient, subject, preview, blocks, nil, [])

  defp deliver_transactional(recipient, subject, preview, blocks, action),
    do: deliver_transactional(recipient, subject, preview, blocks, action, [])

  defp deliver_transactional(
         recipient,
         subject,
         preview,
         blocks,
         action,
         opts
       ) do
    rendered =
      Transactional.render(%{
        recipient: one_line(recipient_name(recipient)),
        title: one_line(subject),
        preview: one_line(preview),
        blocks: blocks,
        action: action,
        secondary_action: Keyword.get(opts, :secondary_action)
      })

    deliver(
      recipient_email(recipient),
      one_line(subject),
      rendered.text,
      rendered.html,
      Keyword.get(opts, :headers, [])
    )
  end

  defp recipient_name(%Admin.Staff{email: email}), do: email
  defp recipient_name(%Accounts.Membership{} = member), do: Accounts.member_display_name(member)
  defp recipient_name(email) when is_binary(email), do: email
  defp recipient_email(%Admin.Staff{email: email}), do: email
  defp recipient_email(%Accounts.Membership{email: email}), do: email
  defp recipient_email(email) when is_binary(email), do: email

  defp deliver(nil, _subject, _text, _html, _headers), do: {:error, :no_contact_email}

  defp deliver(to, subject, text, html, headers) do
    if suppression = Mail.suppression_for(to) do
      # `to` hard-bounced or filed a spam complaint (recorded from the
      # Postmark webhook). Sending again only degrades sender reputation, so
      # skip it — and say WHY, because "why did mail stop" is the operator's
      # first question. The {:ok, _} shape keeps callers' success match intact.
      Logger.info(
        "mail_suppressed recipient=#{redact_email(to)} subject=#{inspect(subject)} " <>
          "reason=#{suppression.reason} detail=#{inspect(suppression.detail)}"
      )

      {:ok, %{suppressed: true}}
    else
      new()
      |> to(to)
      |> from(from())
      |> reply_to("support@emisar.dev")
      |> subject(subject)
      |> text_body(text)
      |> html_body(html)
      |> put_extra_headers(headers)
      |> put_provider_option(:track_opens, false)
      |> put_provider_option(:track_links, "None")
      |> Mailer.deliver()
    end
  end

  defp put_extra_headers(email, headers),
    do: Enum.reduce(headers, email, fn {key, value}, acc -> header(acc, key, value) end)

  @doc """
  Internal — a log-safe label for a failed delivery: its HTTP status, error
  atom or error type, never the whole reason, because a provider's error body
  can echo the recipient's address.
  """
  def failure_label({status, _body}) when is_integer(status), do: "http_#{status}"
  def failure_label({kind, _detail}) when is_atom(kind), do: Atom.to_string(kind)
  def failure_label(reason) when is_atom(reason), do: Atom.to_string(reason)
  def failure_label(%{__struct__: module}), do: inspect(module)
  def failure_label(_reason), do: "unclassified"

  # Log recipients coarsely — first char + domain — so a suppression line
  # in the drain doesn't carry a full address.
  defp redact_email(email) when is_binary(email) do
    case String.split(email, "@", parts: 2) do
      [local, domain] -> String.first(local) <> "***@" <> domain
      _ -> "***"
    end
  end
end
