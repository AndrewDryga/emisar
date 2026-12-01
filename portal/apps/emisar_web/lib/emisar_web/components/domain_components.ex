defmodule EmisarWeb.DomainComponents do
  @moduledoc """
  Console components that know an emisar domain concept — a run row, a risk
  tier, a runner's connection state, an install wizard, a pack version.

  Split out of CoreComponents. The distinction that matters: a primitive there
  takes classes and slots and knows nothing about emisar, while these map domain
  state to tone and copy. That is the line design-console-ux draws, and it was
  invisible while all four audiences lived in one 6,836-line file.
  """
  use Phoenix.Component

  use Phoenix.VerifiedRoutes,
    endpoint: EmisarWeb.Endpoint,
    router: EmisarWeb.Router,
    statics: EmisarWeb.static_paths()

  import EmisarWeb.CoreComponents
  alias Emisar.Runs
  alias EmisarWeb.{FleetStates, TimeHelpers, URLHelpers}
  alias Phoenix.LiveView.JS

  # The one spelling of the runner self-update, read by both surfaces that ask
  # for it — the page notice and the per-row version chip's tooltip — so an
  # operator is never told two different things to run.
  @runner_update_command "sudo emisar update"

  @doc """
  The fleet posture line: how many runners are online, and — only when there
  are any — how many are offline, pending, or disabled.

  Two pages answer the same question about the same fleet: the operator's
  runners page and the staff account view. The staff view reads durable
  connect/disconnect columns rather than live presence, so it normalises its
  own keys at the call site; everything after that — the dots, the words, and
  the healthy-by-absence rule — is this component, which is what the comment
  on the staff copy used to promise in prose.

  Zero online is not a healthy state: green is a real pass/healthy fact
  (design-system §3.1), so the dot only goes brand once a host is reachable.
  """
  attr :counts, :map,
    required: true,
    doc: "%{online:, offline:, pending:, disabled:} — the caller maps its own key names"

  def fleet_posture(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-5 gap-y-1 pb-4 text-xs">
      <span class="flex items-center gap-1.5">
        <.status_dot tone={if @counts.online > 0, do: :brand, else: :neutral} size={:sm} />
        <span class="tabular-nums text-zinc-400">
          {@counts.online} {FleetStates.label(:online)}
        </span>
      </span>
      <span :if={@counts.offline > 0} class="flex items-center gap-1.5">
        <.status_dot tone={:amber} size={:sm} />
        <span class="tabular-nums text-amber-300">
          {@counts.offline} {FleetStates.label(:offline)}
        </span>
      </span>
      <span :if={@counts.pending > 0} class="flex items-center gap-1.5">
        <.status_dot tone={:amber} size={:sm} />
        <span class="tabular-nums text-amber-300">
          {@counts.pending} {FleetStates.label(:pending)}
        </span>
      </span>
      <span :if={@counts.disabled > 0} class="flex items-center gap-1.5">
        <.status_dot tone={:neutral} size={:sm} />
        <span class="tabular-nums text-zinc-400">
          {@counts.disabled} {FleetStates.label(:disabled)}
        </span>
      </span>
    </div>
    """
  end

  @doc """
  The "Automatic cleanup" card in a list page's rail: how long before this page
  stops keeping something, with the schedule behind the usual lock.

  Packs and runners both retire what nobody reports any more, and both put that
  control in the same place with the same frame — down to the island-container
  exception it earns as a self-contained control card. The period, the sentence
  explaining it, and the manual-sweep button are each page's own, because they
  describe different things going away.
  """
  attr :id, :string, required: true, doc: ~s(the card, e.g. "packs-cleanup")
  attr :setting_id, :string, required: true, doc: ~s(the gate, e.g. "pack-retention")
  attr :can_change?, :boolean, required: true
  attr :value, :string, required: true, doc: "the current period, for the locked branch"
  attr :who_can_change, :string, required: true
  attr :form_id, :string, required: true
  attr :change_event, :string, required: true
  attr :select_name, :string, required: true
  attr :select_label, :string, required: true
  attr :options, :list, required: true
  slot :description, required: true, doc: "what this page stops keeping"
  slot :gated, doc: "more of the control, shown only to someone who may change it"
  slot :inner_block, doc: "anything outside the gate — the manual sweep button"

  def retention_card(assigns) do
    ~H"""
    <div>
      <h3 class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
        Housekeeping
      </h3>
      <div id={@id} class="mt-3 rounded-xl border border-zinc-800/80 p-4">
        <h4 class="text-sm font-medium text-zinc-100">Automatic cleanup</h4>
        <p class="mt-1 text-xs leading-relaxed text-zinc-400">
          {render_slot(@description)}
        </p>
        <.gated_setting
          id={@setting_id}
          can_change?={@can_change?}
          value={@value}
          who_can_change={@who_can_change}
          class="mt-3"
        >
          <form id={@form_id} phx-change={@change_event}>
            <.select name={@select_name} aria-label={@select_label} options={@options} />
          </form>
          {render_slot(@gated)}
        </.gated_setting>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc "The copyable first-request prompt shared by onboarding and agent setup."
  attr :id, :string, required: true
  attr :class, :string, default: nil

  def agent_example_prompt(assigns) do
    ~H"""
    <.code_panel
      id={@id}
      label="Example prompt"
      copy
      copy_label="Copy prompt"
      wrap
      class={@class}
      code="Check my hosts via emisar — load, memory, disk, and any failed services — and flag anything that needs attention."
    />
    """
  end

  @doc """
  The fields of an operator-created MCP key: its name, an optional description,
  and an optional expiry. The AI agents custom key and a service account's key
  both mint through these, inside the caller's own `<.simple_form>`, so each
  form keeps its id, events, and actions.
  """
  attr :form, Phoenix.HTML.Form, required: true
  attr :name_placeholder, :string, default: "e.g. Claude Desktop on laptop"

  def api_key_fields(assigns) do
    ~H"""
    <%!-- autocomplete="off": this names a KEY, not a person, but the field is
         labeled "Name" — enough for a browser to offer the operator's own. --%>
    <.input
      field={@form[:name]}
      type="text"
      label="Name"
      autocomplete="off"
      placeholder={@name_placeholder}
      required
    />

    <.input
      field={@form[:description]}
      type="textarea"
      label="Description (optional)"
      placeholder="What is this key for? Who uses it?"
      rows="2"
    />

    <.expiry_date_field field={@form[:expires_at]}>
      Leave blank to expire the key in 1 year. Rotation never changes this date.
    </.expiry_date_field>
    """
  end

  @doc """
  The optional expiration date of a credential: a date input with the browser's
  calendar, plus presets that fill it in. The date posts as `YYYY-MM-DD` and the
  key works through the end of that UTC day (`Emisar.BrowserInput.expiry/1`).
  The inner block says what leaving it blank means for this credential.
  """
  attr :field, Phoenix.HTML.FormField, required: true
  slot :inner_block, required: true

  def expiry_date_field(assigns) do
    assigns =
      assign(assigns,
        today: Date.to_iso8601(Date.utc_today()),
        value: expiry_date_value(assigns.field.value),
        presets: [{"1 month", 1}, {"6 months", 6}, {"1 year", 12}, {"5 years", 60}]
      )

    ~H"""
    <div class="space-y-1.5">
      <.input
        field={@field}
        type="date"
        label="Expiration date (UTC, optional)"
        value={@value}
        min={@today}
      />
      <div class="flex flex-wrap gap-1.5" role="group" aria-label="Set the expiration date">
        <.button
          :for={{label, months} <- @presets}
          type="button"
          variant={:secondary}
          size={:sm}
          phx-click={
            JS.dispatch("emisar:expiry-preset", to: "##{@field.id}", detail: %{months: months})
          }
        >
          {label}
        </.button>
      </div>
      <p class="text-xs leading-relaxed text-zinc-400">
        {render_slot(@inner_block)} The key works through the end of that day.
      </p>
    </div>
    """
  end

  # A validated form holds the parsed expiry, and a date input shows nothing
  # unless its value is a bare `YYYY-MM-DD`.
  defp expiry_date_value(%DateTime{} = expires_at),
    do: expires_at |> DateTime.to_date() |> Date.to_iso8601()

  defp expiry_date_value(value), do: value

  @doc """
  A newly minted API key, shown once: the note to copy it now and the secret in a
  copyable panel. Place it in a `space-y-*` stack.
  """
  attr :id, :string, required: true, doc: "the secret panel's id"
  attr :secret, :string, required: true

  def new_api_key(assigns) do
    ~H"""
    <%!-- AMBER: a single-secret reveal wears the pending tone
         (design-system §8.1) — the key is in the operator's hands
         and unrecoverable once they leave, which is exactly the
         "act before you move on" state amber names. Matches the
         install wizard and the rotation reveal; one event, one
         color, everywhere. --%>
    <.event_block icon="identity.credential" tone={:amber} title="API key created">
      <:body>
        Copy the API key below before you leave this page; we won't show it again.
        <.doc_link href={~p"/docs/agents-and-keys"}>Manage agents & keys docs</.doc_link>
      </:body>
    </.event_block>

    <.code_panel id={@id} label="API key" copy copy_label="Copy key" code={@secret} />
    """
  end

  @doc """
  How an app calls emisar's MCP endpoint over HTTP with an API key: the server URL
  to copy and the Bearer header to set. The inner block adds what to do next.
  """
  attr :id, :string, required: true, doc: "the server URL line's id"
  attr :base_url, :string, required: true
  slot :inner_block

  def mcp_http_setup(assigns) do
    ~H"""
    <div class="space-y-3">
      <.code_line
        id={@id}
        label="Server URL"
        value={@base_url <> "/api/mcp/rpc"}
        copy_label="Copy URL"
      />
      <p class="text-sm text-zinc-400">
        Set the Authorization header to
        <.inline_code surface={:prominent} size={:sm}>Bearer</.inline_code>
        followed by a space and the API key above. {render_slot(@inner_block)}
        <.doc_link href={~p"/docs/connect-cli-agent" <> "#direct-http"}>Direct HTTP setup</.doc_link>
      </p>
    </div>
    """
  end

  @doc "Quiet connection feedback shared by runner and agent setup."
  attr :id, :string, required: true
  attr :state, :atom, default: :waiting, values: [:waiting, :delayed, :connected]
  attr :title, :string, required: true
  slot :inner_block, required: true
  slot :details

  def connection_status(assigns) do
    {tone, title_class} =
      case assigns.state do
        :waiting -> {:neutral, "text-zinc-300"}
        :delayed -> {:amber, "text-amber-300"}
        :connected -> {:brand, "text-brand-300"}
      end

    assigns = assigns |> assign(:tone, tone) |> assign(:title_class, title_class)

    ~H"""
    <div
      id={@id}
      role="status"
      aria-live="polite"
      aria-atomic="true"
      data-state={@state}
      class="flex max-w-prose items-start gap-3"
    >
      <%!-- The marker sits in the same 16px column + 12px gap as a
           status_note's icon, so when the two stack (a credential note over
           this wait line) their text starts on one edge. (20px primary line -
           6px marker) / 2 = 7px. --%>
      <span class="flex w-4 shrink-0 justify-center pt-[7px]">
        <.status_dot
          tone={@tone}
          animate={if @state == :connected, do: :none, else: :pulse}
          size={:sm}
        />
      </span>
      <div class="min-w-0">
        <p class={["text-sm font-medium leading-5", @title_class]}>
          {@title}
        </p>
        <p class="mt-1 text-xs leading-5 text-zinc-400">{render_slot(@inner_block)}</p>
        <div :if={@details != []} class="mt-4">{render_slot(@details)}</div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :facts, :map, required: true

  def runner_key_expiry(assigns) do
    ~H"""
    <span id={@id}>
      <%= cond do %>
        <% not @facts.known? -> %>
          Key expiry unknown
        <% is_nil(@facts.expires_at) -> %>
          Key has no expiration date
        <% true -> %>
          <span class={@facts.expired? && "text-rose-300"}>
            {if @facts.expired?, do: "Key expired", else: "Key expires"}
            <TimeHelpers.local_time
              id={"#{@id}-time"}
              value={@facts.expires_at}
              mode={:relative}
              styled_tooltip
            />
          </span>
      <% end %>
    </span>
    """
  end

  @doc """
  Banner shown above billing surfaces when an account is in payment recovery,
  approaching a scheduled end, expired, or waiting for a trustworthy billing
  state. Shared by Billing and the dashboard so each lifecycle state has one
  severity and one explanation.

  Pass a `:cta` slot for the billing action — the payment update or keep button
  on the billing page, a link to that page on the dashboard — and omit it where
  the viewer can't manage billing.

      <.subscription_banner
        entitlement_state={@summary.entitlement_state}
        status={@summary.subscription_status}
      >
        <:cta :if={Billing.subject_can_manage_billing?(@current_subject)}>…</:cta>
      </.subscription_banner>
  """
  attr :entitlement_state, :atom, default: :free
  attr :status, :any, default: nil
  attr :scheduled_action, :any, default: nil
  attr :scheduled_effective_at, :any, default: nil
  attr :class, :any, default: nil
  slot :cta

  def subscription_banner(assigns) do
    assigns =
      assign(
        assigns,
        :alert,
        subscription_alert(assigns.entitlement_state, assigns.status, assigns.scheduled_action)
      )

    ~H"""
    <.callout
      :if={@alert}
      tone={@alert.tone}
      icon="state.warning"
      title={@alert.title}
      class={@class}
    >
      <%= if @alert.show_effective_at && @scheduled_effective_at do %>
        Your paid features stay available until
        <TimeHelpers.local_time
          id="subscription-access-changes-at"
          value={@scheduled_effective_at}
          class="inline"
        />. Your account then switches to the Free plan.
      <% else %>
        {@alert.body}
      <% end %>
      <:action :if={@cta != []}>{render_slot(@cta)}</:action>
    </.callout>
    """
  end

  defp subscription_alert(:dunning, _status, _scheduled_action),
    do: %{
      tone: :rose,
      title: "Payment overdue",
      body:
        "Your paid features stay available while Paddle retries the payment. Update your payment details.",
      show_effective_at: false
    }

  defp subscription_alert(:ending, _status, "pause"),
    do: %{
      tone: :amber,
      title: "Subscription pausing",
      body:
        "Your paid features stay available until the scheduled pause. Your account then switches to the Free plan.",
      show_effective_at: true
    }

  defp subscription_alert(:ending, _status, _scheduled_action),
    do: %{
      tone: :amber,
      title: "Subscription ending",
      body:
        "Your paid features stay available until the scheduled cancellation. Your account then switches to the Free plan.",
      show_effective_at: true
    }

  defp subscription_alert(:expired, status, scheduled_action)
       when status == "paused" or (scheduled_action == "pause" and status != "canceled"),
       do: %{
         tone: :amber,
         title: "Subscription paused",
         body:
           "This account is on the Free plan. Resume your subscription to restore paid features.",
         show_effective_at: false
       }

  defp subscription_alert(:expired, _status, _scheduled_action),
    do: %{
      tone: :amber,
      title: "Subscription ended",
      body: "This account is on the Free plan. Choose a paid plan to restore paid features.",
      show_effective_at: false
    }

  defp subscription_alert(:unresolved, _status, _scheduled_action),
    do: %{
      tone: :rose,
      title: "Billing status unavailable",
      body: "We couldn't confirm your subscription. Paid features are temporarily unavailable.",
      show_effective_at: false
    }

  defp subscription_alert(_entitlement_state, _status, _scheduled_action), do: nil

  @doc """
  A compact run-summary row — the action_id (mono), an optional target-runner +
  relative time, and the run's status badge — linking to the run. Used by the
  "recent runs" lists. Pass `show_runner` where the target isn't already implied
  by the surrounding page (the dashboard); omit it on a runner's own page.
  `show_source` adds the human-vs-LLM origin badge — the product's thesis in
  one glyph — where the digest doesn't have a Source column.
  """
  attr :run, :map, required: true
  attr :show_runner, :boolean, default: false
  attr :show_source, :boolean, default: false
  attr :current_account, :map, required: true

  attr :padding, :string,
    default: "px-5 py-3",
    doc: "row inset — a canvas-naked list passes a flush variant"

  def run_row(assigns) do
    ~H"""
    <.link
      navigate={~p"/app/#{@current_account}/runs/#{@run.id}"}
      class={[
        "flex items-center gap-3 rounded-md transition hover:bg-white/[0.04]",
        @padding
      ]}
    >
      <div class="min-w-0 flex-1">
        <%!-- The action id is the run's identity — on a phone it wraps to show
             in full rather than clipping; the wider desktop row still truncates
             to keep the list scannable. dotted_mono breaks at the id's dots,
             never mid-token ("caddy.reverse_proxy_upstr/eams" read as broken). --%>
        <div class="break-words font-mono text-sm text-zinc-200 sm:truncate">
          <.dotted_mono value={@run.action_id} />
        </div>
        <%!-- Attribution rides the meta line — the accountable HUMAN plus the
             channel: "by maya@… via portal", "by jordan@… via Claude Code -
             on-call" (an MCP run's human is its key's owner). No icon, no
             column — the digest row is content left, status right. --%>
        <div class="truncate text-xs text-zinc-400">
          <span :if={@show_runner && @run.runner}>{"on #{@run.runner.name} · "}</span>
          <TimeHelpers.local_time
            id={"digest-run-#{@run.id}"}
            value={@run.inserted_at}
            mode={:relative}
          />
          <span :if={@show_source && run_attribution(@run)}>· {run_attribution(@run)}</span>
        </div>
      </div>
      <%!-- Status hugs the right edge — flush with "View all" and the content
           column. A fixed-width column left it floating ~40px in from the edge,
           reading unanchored; a single trailing status reads cleanest against
           the edge. --%>
      <span class="shrink-0">
        <.status_badge status={@run.status} />
      </span>
    </.link>
    """
  end

  # "by <who>" (+ " via <agent>" for MCP) — who is the accountable HUMAN by
  # NAME (email fallback): the requesting user, or an MCP run's key owner.
  # "via portal" is the default channel and says nothing, so it's dropped;
  # the MCP agent name IS the signal (human vs agent origin) and stays. A run
  # with no recorded human (legacy rows, the runbook engine) shows only its
  # channel; nil hides the segment entirely. Runs.run_who_via/1 is the shared
  # who/via projection (also feeds the runs list + run detail).
  defp run_attribution(run) do
    case Runs.run_who_via(run) do
      {nil, nil} -> nil
      {who, nil} -> "by #{who}"
      {nil, channel} -> "via #{channel}"
      {who, channel} -> "by #{who} via #{channel}"
    end
  end

  @doc """
  The dispatch ORIGIN of a run — a small leading icon + the actor label on one
  truncating line. The ICON (not color) distinguishes an LLM/MCP-dispatched run
  (sparkles — the same glyph as the AI agents menu item) from an operator (a
  person) or a runbook, so agent-origin is pre-attentive without
  spending the emerald-means-allowed semantic on it (who dispatched is metadata,
  not an outcome). The canonical origin shape — reuse it instead of re-pairing an
  icon with an actor label. The caller caps the width (`max-w-*`) where the column
  is tight; the label always stays one line.

      <.source_badge
        id={"run-source-\#{run.id}"}
        source={run.source}
        label={accountable_actor_label(Runs.run_who_via(run))}
        class="max-w-[12rem] text-xs"
      />
  """
  attr :source, :any,
    required: true,
    doc: "the run's `source` enum — :operator/:mcp/:runbook"

  attr :label, :string,
    required: true,
    doc: "the actor label, e.g. `accountable_actor_label(Runs.run_who_via(run))`"

  attr :id, :string, required: true, doc: "unique tooltip id for this rendered source badge"
  attr :class, :string, default: nil

  def source_badge(assigns) do
    assigns = assign(assigns, :source_tooltip, source_tooltip(assigns.source))

    ~H"""
    <span class={["emisar-icon-mono inline-flex min-w-0 items-center gap-1.5 text-zinc-400", @class]}>
      <.tooltip
        id={@id}
        text={@source_tooltip}
        aria_label={@source_tooltip}
        class="shrink-0"
      >
        <.icon name={source_icon(@source)} class="h-3.5 w-3.5 text-zinc-500" />
      </.tooltip>
      <span class="truncate" title={@label}>{@label}</span>
    </span>
    """
  end

  defp source_icon(:mcp), do: "product.agent"

  defp source_icon(:runbook), do: "product.runbook"

  defp source_icon(_operator), do: "identity.person"

  defp source_tooltip(:mcp), do: "Dispatched via MCP"

  defp source_tooltip(:runbook), do: "Dispatched by a runbook"

  defp source_tooltip(_operator), do: "Dispatched by an operator"

  @doc """
  A runner's connection `status_badge`, toned to caution when the runner is up
  but on an unsupported version. "connected" stays the word — the primary fact
  is that it's reachable (and, warn-only by default, still dispatching) — while
  the amber tone plus the rose version chip beside it flag that it needs
  upgrading. Below-minimum is advisory on a runner, unlike a hard-blocked MCP
  bridge (which the agents page reads as "unsupported" outright), so here we
  degrade the tone, never the word.
  """
  attr :state, :atom, required: true, values: [:online, :offline, :disabled, :pending]
  attr :version, :string, default: nil
  attr :class, :string, default: ""

  def runner_status_badge(assigns) do
    ~H"""
    <.status_badge
      status={FleetStates.label(@state)}
      tone={runner_status_tone(@state, @version)}
      class={@class}
    />
    """
  end

  # Only an ONLINE runner earns the caution recolor: offline/pending already
  # read amber and disabled reads neutral, so a stale version adds no new alarm
  # there — and nil lets the badge keep the word's own tone.
  defp runner_status_tone(:online, version) do
    if Emisar.Compat.runner_status(version) == :unsupported, do: :amber
  end

  defp runner_status_tone(_state, _version), do: nil

  @doc """
  A quiet frame for a user-authored artifact that must remain visually distinct
  from the page controls around it, such as runbook operator instructions.
  """
  attr :class, :string, default: nil
  slot :inner_block, required: true

  def artifact_panel(assigns) do
    ~H"""
    <article class={[
      "min-w-0 overflow-hidden rounded-xl border border-zinc-800/70 p-5",
      @class
    ]}>
      {render_slot(@inner_block)}
    </article>
    """
  end

  @doc """
  Plan-gate note for a documented feature: a quiet trailing sentence — "Only
  available on <tier>" — that goes at the END of the feature's paragraph (not a
  badge by the heading), the tier name linking to pricing so a reader on a lower
  plan sees it's not on theirs. `tier: :team` → Team and Enterprise;
  `tier: :enterprise` → Enterprise only.

      <p>… what the feature does. <.plan_note tier={:enterprise} /></p>
  """
  attr :tier, :atom, required: true, values: [:team, :enterprise]
  attr :class, :string, default: nil

  def plan_note(assigns) do
    ~H"""
    <span class={["text-zinc-400", @class]}>
      Only available on <.plan_link name={plan_note_label(@tier)} title={plan_note_title(@tier)} />.
    </span>
    """
  end

  @doc """
  A plan name in prose — the one amber face for naming a plan, linking to
  pricing. `plan_note/1` composes it; use it directly when a sentence names
  plans inline (retention windows, per-plan limits).
  """
  attr :name, :string, required: true
  attr :title, :string, default: nil

  def plan_link(assigns) do
    ~H"""
    <.link
      href={~p"/pricing"}
      title={@title}
      class="font-medium text-amber-400/80 underline decoration-amber-400/25 underline-offset-2 transition-colors hover:text-amber-300 hover:decoration-amber-400/60"
    >{@name}</.link>
    """
  end

  defp plan_note_label(:team), do: "Team & Enterprise"

  defp plan_note_label(:enterprise), do: "Enterprise"

  defp plan_note_title(:team), do: "Available on the Team and Enterprise plans. See pricing."

  defp plan_note_title(:enterprise), do: "Available on the Enterprise plan. See pricing."

  @doc """
  Self-reported MCP client metadata — the operator-configured key/value map an
  MCP caller sends so its Emisar activity can be correlated with the customer's
  own MDM / EDR / device inventory. Rendered as a labeled definition list and
  explicitly marked self-reported, so it is never mistaken for verified device
  posture. Renders nothing when there is no metadata.

      <.mcp_client_metadata metadata={@run.mcp_client_metadata} />
  """
  attr :metadata, :map, default: %{}
  attr :class, :string, default: nil

  def mcp_client_metadata(assigns) do
    ~H"""
    <section :if={is_map(@metadata) and @metadata != %{}} class={@class}>
      <.section_header title="Client metadata">
        <:subtitle>
          Self-reported by the MCP client, not verified by emisar.
        </:subtitle>
      </.section_header>
      <dl class="grid grid-cols-1 gap-x-10 gap-y-3 sm:grid-cols-2">
        <div :for={{key, value} <- Enum.sort(@metadata)} class="min-w-0">
          <dt
            class="truncate font-mono text-[11px] uppercase tracking-wide text-zinc-400"
            title={key}
          >
            {key}
          </dt>
          <dd class="mt-0.5 truncate text-sm text-zinc-200" title={to_string(value)}>{value}</dd>
        </div>
      </dl>
    </section>
    """
  end

  @doc """
  A compound identity as a two-half tag: the CATEGORY muted on the left, the
  specific VALUE brighter on the right, split by a divider. Use it wherever an
  identity only reads correctly as a pair — a runner's group + name, a grant's
  `group`/`runner`/`pack` + the thing it names. A single-value label stays a
  `<.chip>`; a pair crammed into one chip as `"Group: x"` is the shape this
  replaces. Informative, so it stays zinc even inside a rose block.

  The pair is ONE unbreakable unit: it wraps whole to the next line of its
  `flex flex-wrap` row, and only when a single tag is wider than that row does
  the value half ellipsize (its `title` keeps the value readable). Left to
  break, the value wrapped under its own label and stranded the divider beside
  the empty half.

      <.identity_tag category="group" value="va1-cassandra" />
      <.identity_tag category={runner.group} value={runner.name} />
      <.identity_tag category="runner" title={runner_id}>
        <.removed_runner runner_id={runner_id} />
      </.identity_tag>
  """
  attr :category, :string, required: true
  attr :value, :string, default: nil, doc: "the value half; omit when passing a slot"
  attr :class, :string, default: nil
  attr :rest, :global, doc: "extra attributes (e.g. title for the full id)"
  slot :inner_block

  def identity_tag(assigns) do
    ~H"""
    <span
      class={[
        "inline-flex max-w-full items-stretch overflow-hidden rounded-sm font-mono text-[11px] ring-1 ring-zinc-700/60",
        @class
      ]}
      {@rest}
    >
      <span class="shrink-0 whitespace-nowrap bg-zinc-800/50 px-1.5 py-0.5 text-zinc-400">
        {@category}
      </span>
      <span class="truncate border-l border-zinc-700/60 px-1.5 py-0.5 text-zinc-300" title={@value}>
        {@value}{render_slot(@inner_block)}
      </span>
    </span>
    """
  end

  @doc """
  The honest label for a run's runner after the runner row itself was removed —
  unlinked, because its detail route can only land on "Runner not found.", with
  the full runner id preserved in the `title` for forensics.

      <.removed_runner runner_id={run.runner_id} />
  """
  attr :runner_id, :string, default: nil
  attr :class, :string, default: nil

  def removed_runner(assigns) do
    ~H"""
    <span class={["truncate", @class]} title={@runner_id}>Removed runner</span>
    """
  end

  @doc """
  An update icon for a runner or the emisar-mcp bridge, driven by `Emisar.Compat`.
  Current and unknown versions render nothing. Optional updates stay neutral;
  versions below the minimum use rose. The tooltip explains the state and gives
  a copyable update command. MCP commands preserve this deployment's origin and
  let the operator choose the affected machine's OS.

      <.version_chip kind={:runner} version={runner.runner_version} />
  """
  attr :kind, :atom, required: true, values: [:runner, :mcp]
  attr :version, :string, default: nil

  attr :id, :string,
    default: nil,
    doc: "unique tooltip id — pass a per-row id where the chip repeats"

  attr :class, :string, default: nil
  attr :base_url, :string, default: nil
  attr :detected_os, :atom, default: :linux, values: [:linux, :windows, :macos]
  attr :on_os_change, :string, default: nil

  def version_chip(assigns) do
    assigns =
      assigns
      |> assign(:status, version_status(assigns.kind, assigns.version))
      |> assign(:command, if(assigns.kind == :runner, do: @runner_update_command))
      |> assign(:mcp_commands, version_chip_mcp_commands(assigns.kind, assigns.base_url))

    ~H"""
    <.tooltip
      :if={@status in [:outdated, :unsupported]}
      id={@id}
      text={version_chip_title(@kind, @status, @version)}
      command={@command}
      aria_label={if @status == :unsupported, do: "Update required", else: "Update available"}
      align={:responsive}
      class={[@class, @status == :unsupported && "emisar-icon-mono"]}
    >
      <.icon
        name="state.update_available"
        class={"h-3.5 w-3.5 #{if @status == :unsupported, do: "text-rose-400", else: "text-zinc-500"}"}
      />
      <:content :if={@kind == :mcp}>
        <div class="w-80 max-w-[calc(100vw-3.25rem)] space-y-2">
          <p>{version_chip_title(@kind, @status, @version)}</p>
          <%= case @mcp_commands do %>
            <% {:ok, commands} -> %>
              <.os_switch detected={@detected_os} tabs={commands} on_change={@on_os_change} />
              <div
                :for={tab <- commands}
                data-os={tab.os}
                class={tab.os != @detected_os && "hidden"}
              >
                <.code_line id={"#{@id}-command-#{tab.os}"} value={tab.command} />
              </div>
            <% {:error, :insecure_base_url} -> %>
              <p>Open emisar over HTTPS to get a secure install command.</p>
            <% _error -> %>
              <p>The install command is unavailable. Reload the page to try again.</p>
          <% end %>
        </div>
      </:content>
    </.tooltip>
    """
  end

  defp version_status(:runner, version), do: Emisar.Compat.runner_status(version)

  defp version_status(:mcp, version), do: Emisar.Compat.mcp_status(version)

  @doc """
  The ONE operator-facing spelling of a release number: `v`-prefixed, matching
  the runners list, `emisar --version`, and the release tags. `Emisar.Compat`
  stores versions bare because they are comparison values, so the spelling is
  the web's to apply — three console surfaces printed `v0.10.0`, `0.10.0`, and
  "behind 0.19.0" for the same kind of fact. A blank/unknown version has no
  label; the caller renders its own em-dash placeholder.

  Note this is for a VERSION, never a requirement string — `runner_minimum/0`
  is `">= 0.10.0"` and must stay exactly as configured.
  """
  def version_label(version) when is_binary(version) and version != "", do: "v" <> version

  def version_label(_version), do: nil

  # Both runner states point at the same fix, so both hand over the command
  # instead of spelling it into the sentence — the bubble carries it as the
  # copyable row the page notice uses, and the prose just says to run it.
  defp version_chip_title(:runner, :unsupported, _version) do
    "Below the minimum runner version #{Emisar.Compat.runner_minimum()}. Run the command " <>
      "on this host; it keeps the configuration and restarts the service."
  end

  # Names the release the operator would get and the one they are on, the way
  # an update prompt should — never the requirement string that decided it.
  defp version_chip_title(:runner, :outdated, version) do
    "Runner #{version_label(Emisar.Compat.runner_target())} is available#{version_from(version)}. " <>
      "Run the command on this host; it keeps the configuration and restarts the service."
  end

  defp version_chip_title(:mcp, :unsupported, _version) do
    "Below the minimum emisar-mcp version #{Emisar.Compat.mcp_minimum()}. " <>
      "Run the installer on that machine, then restart its LLM client."
  end

  defp version_chip_title(:mcp, :outdated, version) do
    "emisar-mcp #{version_label(Emisar.Compat.mcp_target())} is available#{version_from(version)}. " <>
      "Re-run the installer on that machine, then restart its LLM client."
  end

  defp version_chip_mcp_commands(:mcp, base_url) when is_binary(base_url) do
    with {:ok, shell} <- URLHelpers.mcp_install_command(base_url),
         {:ok, windows} <- URLHelpers.mcp_windows_install_command(base_url) do
      {:ok,
       [
         %{os: :linux, label: "Linux", command: shell},
         %{os: :windows, label: "Windows", command: windows},
         %{os: :macos, label: "macOS", command: shell}
       ]}
    end
  end

  defp version_chip_mcp_commands(_kind, _base_url), do: nil

  defp version_from(version) when is_binary(version) and version != "",
    do: "; this one is on #{version_label(version)}"

  defp version_from(_version), do: ""

  @doc """
  Actionable upgrade instructions for stale runner or emisar-mcp versions.
  Renders one notice for all stale versions passed by a list page, or for the
  single version on a detail page. Current and unknown versions render nothing.

      <.version_upgrade_notice
        id="runner-upgrade"
        kind={:runner}
        versions={Enum.map(runners, & &1.runner_version)}
        base_url={base_url}
      />
  """
  attr :id, :string, required: true
  attr :kind, :atom, required: true, values: [:runner, :mcp]
  attr :versions, :list, required: true
  attr :base_url, :string, required: true

  attr :scope, :atom,
    default: :list,
    values: [:list, :single],
    doc: "`:list` scopes the count to \"on this page\"; `:single` is one entity's own detail page"

  attr :class, :string, default: nil

  def version_upgrade_notice(assigns) do
    statuses = Enum.map(assigns.versions, &version_status(assigns.kind, &1))
    status = version_upgrade_status(statuses)
    unsupported_count = Enum.count(statuses, &(&1 == :unsupported))
    outdated_count = Enum.count(statuses, &(&1 == :outdated))
    affected_count = unsupported_count + outdated_count

    assigns =
      assigns
      |> assign(:status, status)
      |> assign(:affected_count, affected_count)
      |> assign(:unsupported_count, unsupported_count)
      |> assign(:outdated_count, outdated_count)
      |> assign(:command, version_upgrade_command(assigns.kind, assigns.base_url))

    ~H"""
    <%!-- Required updates share the fully rose icon used beside each version.
         An available update stays neutral: it can wait. --%>
    <.callout
      :if={@status in [:outdated, :unsupported]}
      id={@id}
      tone={(@status == :unsupported && :rose) || :neutral}
      icon="state.update_available"
      title={version_upgrade_title(@kind, @status, @affected_count)}
      class={[@class, @status == :unsupported && "emisar-icon-mono"]}
    >
      <div class="space-y-4">
        <%= case @command do %>
          <% {:ok, command} -> %>
            <p>{version_upgrade_message(@kind, @scope, @unsupported_count, @outdated_count)}</p>
            <.code_line id={"#{@id}-command"} value={command} />
          <% {:error, :insecure_base_url} -> %>
            <p>{version_upgrade_fact(@kind, @unsupported_count, @outdated_count)}</p>
            <.install_transport_refusal variant={:note} />
          <% _error -> %>
            <p>{version_upgrade_fact(@kind, @unsupported_count, @outdated_count)}</p>
            <.install_command_unavailable variant={:note} />
        <% end %>
      </div>
    </.callout>
    """
  end

  defp version_upgrade_status(statuses) do
    cond do
      :unsupported in statuses -> :unsupported
      :outdated in statuses -> :outdated
      true -> :supported
    end
  end

  defp version_upgrade_title(:runner, :unsupported, 1), do: "Runner update required"

  defp version_upgrade_title(:runner, :unsupported, count),
    do: "#{count} runners need an update"

  defp version_upgrade_title(:runner, :outdated, 1), do: "Runner update available"

  defp version_upgrade_title(:runner, :outdated, count),
    do: "Updates available for #{count} runners"

  defp version_upgrade_title(:mcp, :unsupported, _count), do: "MCP bridge update required"

  defp version_upgrade_title(:mcp, :outdated, _count), do: "MCP bridge update available"

  # `:single` scope — the runner's own detail page: the notice describes THIS
  # runner, so it never scopes a count to "on this page".
  defp version_upgrade_message(:runner, :single, unsupported, _outdated) when unsupported > 0 do
    "This runner is below the supported range (#{Emisar.Compat.runner_minimum()}). " <>
      "Run this command on the host to update and restart the runner without losing its configuration:"
  end

  defp version_upgrade_message(:runner, :single, 0, _outdated) do
    "This runner is behind #{version_label(Emisar.Compat.runner_target())}. " <>
      "Run this command on the host to update and restart the runner without losing its configuration:"
  end

  # `:list` scope — the notice sits above a paginated list, so it scopes the
  # count to "on this page" (never "this runner", which reads as one entity when
  # the page holds many). Parallels the agents-list bridge copy below.
  defp version_upgrade_message(:runner, :list, unsupported_count, 0) do
    "#{runner_count_phrase(unsupported_count)} below the supported range " <>
      "(#{Emisar.Compat.runner_minimum()}). " <>
      "Run this command on each affected host to update and restart the runner " <>
      "without losing its configuration:"
  end

  defp version_upgrade_message(:runner, :list, 0, outdated_count) do
    "#{runner_count_phrase(outdated_count)} behind #{version_label(Emisar.Compat.runner_target())}. " <>
      "Run this command on each affected host to update and restart the runner " <>
      "without losing its configuration:"
  end

  defp version_upgrade_message(:runner, :list, unsupported_count, outdated_count) do
    "On this page, #{version_count_label(unsupported_count, "runner")} below the supported " <>
      "range (#{Emisar.Compat.runner_minimum()}) and " <>
      "#{version_count_label(outdated_count, "runner")} behind #{version_label(Emisar.Compat.runner_target())}. " <>
      "Run this command on each affected host to update and restart the runner " <>
      "without losing its configuration:"
  end

  # MCP agents render only as a page-scoped list (there is no per-agent detail
  # view), so the bridge copy always scopes to "on this page" — scope-agnostic.
  defp version_upgrade_message(:mcp, _scope, unsupported_count, outdated_count) do
    version_upgrade_fact(:mcp, unsupported_count, outdated_count) <>
      " Run the command once on each affected machine, then restart its LLM client."
  end

  defp version_upgrade_fact(:mcp, unsupported_count, 0) do
    "#{unsupported_count} #{agent_count_label(unsupported_count)} on this page last connected through a bridge below " <>
      "the supported range (#{Emisar.Compat.mcp_minimum()})."
  end

  defp version_upgrade_fact(:mcp, 0, outdated_count) do
    "#{outdated_count} #{agent_count_label(outdated_count)} on this page last connected through a bridge behind " <>
      "#{version_label(Emisar.Compat.mcp_target())}."
  end

  defp version_upgrade_fact(:mcp, unsupported_count, outdated_count) do
    "On this page, #{unsupported_count} #{agent_count_label(unsupported_count)} last connected through " <>
      "a bridge below the supported range (#{Emisar.Compat.mcp_minimum()}) and " <>
      "#{version_count_label(outdated_count, "agent")} behind #{version_label(Emisar.Compat.mcp_target())}."
  end

  defp version_count_label(1, noun), do: "1 #{noun} is"

  defp version_count_label(count, noun), do: "#{count} #{noun}s are"

  defp version_upgrade_command(:runner, _base_url), do: {:ok, @runner_update_command}

  defp version_upgrade_command(:mcp, base_url), do: URLHelpers.mcp_install_command(base_url)

  @doc "The shared refusal shown when a privileged installer cannot be fetched safely."
  attr :variant, :atom, default: :block, values: [:block, :note]
  attr :class, :string, default: nil

  def install_transport_refusal(%{variant: :note} = assigns) do
    ~H"""
    <.status_note
      icon="security.posture_warning"
      tone={:rose}
      title="Open emisar over HTTPS"
      class={@class}
    >
      Install commands require HTTPS, except on localhost or private IP addresses.
    </.status_note>
    """
  end

  def install_transport_refusal(assigns) do
    ~H"""
    <.event_block
      icon="security.posture_warning"
      tone={:rose}
      title="Open emisar over HTTPS"
      class={@class}
    >
      <:body>
        Install commands require HTTPS, except on localhost or private IP addresses.
      </:body>
    </.event_block>
    """
  end

  @doc "The shared fallback for a portal origin that cannot form a safe install URL."
  attr :variant, :atom, default: :block, values: [:block, :note]
  attr :class, :string, default: nil

  def install_command_unavailable(%{variant: :note} = assigns) do
    ~H"""
    <.status_note
      icon="state.warning"
      tone={:rose}
      title="Couldn't create the install command"
      class={@class}
    >
      Use the manual installation guide or ask an administrator to check the emisar URL.
    </.status_note>
    """
  end

  def install_command_unavailable(assigns) do
    ~H"""
    <.event_block
      icon="state.warning"
      tone={:rose}
      title="Couldn't create the install command"
      class={@class}
    >
      <:body>
        Use the manual installation guide or ask an administrator to check the emisar URL.
      </:body>
    </.event_block>
    """
  end

  @doc """
  Install-a-runner wizard — the standalone `/app/runners/install` page and
  the runners-list empty state. The caller pre-mints the install command and
  passes it as a string (or a refusal atom to render the fallback); after a
  grace period with no runner it flips `show_troubleshooting` to reveal a
  checklist (the host must reach `base_url`).

      <.install_wizard
        install_command={@install_command}
        runners_path={@runners_path}
        keys_path={@keys_path}
      />
  """
  attr :install_command, :any, required: true
  attr :base_url, :string, default: nil
  attr :show_troubleshooting, :boolean, default: false
  attr :runners_path, :string, required: true
  attr :keys_path, :string, required: true
  # The multi-use pointer targets a manage-only page — hide it for callers
  # whose subject can't open it (an in-product link must never 404).
  attr :show_keys_link, :boolean, default: true

  def install_wizard(assigns) do
    ~H"""
    <%!-- CONTENT ON CANVAS, task + rail: the left column follows the
         operator's own timeline — act (command + credential), wait (the live
         status row), recover (troubleshooting, revealed in place) — then the
         script's trust facts as reference. The introduction explains the runner
         before the task; supporting guidance and resources form a right rail
         at xl, stacking below when the work canvas
         cannot keep the primary task wider than the rail. Columns
         separate by AIR alone — hairlines are row-lattice grammar, never
         section chrome (vertical rules belong to the shell). ONE type
         ladder — section_header 16 / body 14 / meta 12; never an uppercase
         eyebrow as a section title. The command is the only contained
         artifact. The credential note is amber because it contains a secret;
         normal connection waiting is neutral. After the grace period, that
         same status turns amber and expands with troubleshooting. --%>
    <div id="runner-install-wizard">
      <.page_intro>
        A runner is the program that runs actions on your server, VM, or container
        and sends the results back to emisar. Install one on each host you want to manage.
        <.doc_link href={~p"/docs/host-install"}>Installation guide</.doc_link>
      </.page_intro>

      <div class="mt-8 xl:grid xl:grid-cols-[minmax(0,1fr)_22rem] xl:gap-x-12">
        <div>
          <%= cond do %>
            <% is_binary(@install_command) -> %>
              <div class="space-y-8">
                <section>
                  <.section_header title="Run on the host" />
                  <p class="mt-3 text-sm leading-relaxed text-zinc-400">
                    Run this command in a terminal on your Linux or macOS host:
                  </p>
                  <%!-- Copy carries the literal string, including its leading
                       HISTCONTROL space; the compact preview deliberately clips. --%>
                  <.code_line
                    id="runner-install-command"
                    value={@install_command}
                    prompt
                    class="mt-3"
                  />
                  <%!-- The one-liner embeds a single-use enrollment key shown
                       only here — a single-secret reveal, so it wears §8.1's
                       naked grammar verbatim: an amber `status_note` at
                       `primary` beside the command's own code panel, never a
                       spine or a box. --%>
                  <.status_note
                    icon="identity.credential"
                    tone={:amber}
                    title="Keep this command private"
                    primary
                    class="mt-5"
                  >
                    This command uses <code class="font-mono text-zinc-300">sudo</code>
                    and includes a single-use enrollment key that expires after 24 hours.
                    Deploying to an autoscaling fleet? Use a
                    <%= if @show_keys_link do %>
                      <.link
                        navigate={@keys_path}
                        class="font-medium text-brand-400 hover:text-brand-300"
                      >reusable enrollment key</.link>.
                    <% else %>
                      reusable enrollment key.
                    <% end %>
                  </.status_note>
                </section>

                <%!-- The existing grace period expands this status; it does
                     not prove failure. Joining still follows the caller's
                     existing navigation behavior. --%>
                <.connection_status
                  id="runner-connection-status"
                  state={if @show_troubleshooting, do: :delayed, else: :waiting}
                  title={
                    if @show_troubleshooting,
                      do: "Still waiting for your runner",
                      else: "Waiting for your runner"
                  }
                >
                  <%= if @show_troubleshooting do %>
                    If you've run the install command, check these on the host:
                  <% else %>
                    You can leave this page. Your runner will appear in
                    <.link
                      navigate={@runners_path}
                      class="text-brand-400 hover:text-brand-300"
                    >Runners</.link>
                    when it connects.
                  <% end %>
                  <:details :if={@show_troubleshooting}>
                    <.steps>
                      <:step>
                        Confirm the host can connect to <code class="break-all font-mono text-zinc-300">{@base_url}</code>.
                      </:step>
                      <:step>
                        Make sure you copied and ran the complete command.
                      </:step>
                      <:step>
                        Check the installer's output for errors. If installation finished, run <code class="font-mono text-zinc-300">sudo emisar doctor</code>.
                      </:step>
                    </.steps>
                    <p class="mt-3 text-sm">
                      <.doc_link href={~p"/docs/runner-fleet" <> "#never-appears"}>Troubleshooting</.doc_link>
                    </p>
                  </:details>
                </.connection_status>

                <%!-- Reference, not task — reads AFTER the wait line so the
                     act→wait pair stays adjacent; a first-run skeptic scans
                     here before pasting. --%>
                <section>
                  <.section_header title="What the installer does" />
                  <ul class="space-y-2.5 text-sm leading-relaxed text-zinc-400">
                    <%!-- mt-[3px]: optically centers the 14px check on the first
                         text line (mt-0.5 sat visibly high). --%>
                    <li class="flex items-start gap-2.5">
                      <.icon
                        name="state.included"
                        class="mt-[3px] h-3.5 w-3.5 flex-none text-brand-400"
                      />
                      <span>Checks the runner download's SHA-256 hash before installing it.</span>
                    </li>
                    <li class="flex items-start gap-2.5">
                      <.icon
                        name="state.included"
                        class="mt-[3px] h-3.5 w-3.5 flex-none text-brand-400"
                      />
                      <span>
                        Installs a background service using systemd on Linux or launchd on macOS.
                      </span>
                    </li>
                    <li class="flex items-start gap-2.5">
                      <.icon
                        name="state.included"
                        class="mt-[3px] h-3.5 w-3.5 flex-none text-brand-400"
                      />
                      <span>Connects to emisar without opening an inbound port.</span>
                    </li>
                  </ul>
                  <div class="mt-4 flex flex-wrap gap-x-6 gap-y-2 text-sm font-medium">
                    <.link
                      href="/install.sh"
                      target="_blank"
                      rel="noopener noreferrer"
                      class="text-brand-400 hover:text-brand-300"
                    >
                      View install script&nbsp;→
                    </.link>
                    <.link
                      href={~p"/trust" <> "#release-integrity"}
                      target="_blank"
                      rel="noopener noreferrer"
                      class="text-brand-400 hover:text-brand-300"
                    >
                      Release verification&nbsp;→
                    </.link>
                  </div>
                </section>
              </div>
            <% @install_command == :mint_failed -> %>
              <.event_block
                icon="state.warning"
                tone={:rose}
                title="Couldn't create the install command"
              >
                <:body>
                  Refresh the page or <.link
                    navigate={@keys_path}
                    class="font-medium text-brand-400 hover:text-brand-300"
                  >create an enrollment key manually</.link>.
                </:body>
              </.event_block>
            <% @install_command == :insecure_transport -> %>
              <.install_transport_refusal />
            <% @install_command == :unavailable -> %>
              <.install_command_unavailable />
            <% true -> %>
              <div class="flex items-center gap-3 text-sm text-zinc-400">
                <.icon name="state.loading" class="h-4 w-4 animate-spin" />
                Generating your install command…
              </div>
          <% end %>
        </div>

        <%!-- Keep the existing resource-list layout and link styling. This
             review changes content, not the rail's visual design. --%>
        <aside class="mt-10 space-y-8 xl:mt-0">
          <.docs_rail title="Adding actions">
            <p>
              A runner offers and runs actions on your host. Actions come in packs: collections
              of related tasks. Once your runner is connected, install the packs you need.
              <.doc_link href={~p"/packs"}>Pack catalog</.doc_link>
            </p>
          </.docs_rail>

          <section>
            <h3 class="mb-3 text-sm font-semibold text-zinc-200">Deployment guides</h3>
            <ul class="divide-y divide-zinc-800/70 border-t border-zinc-800/70">
              <li>
                <.link
                  href={~p"/docs/containers"}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="group -mx-3 flex items-center gap-4 rounded-lg px-3 py-3.5 transition hover:bg-white/[0.04]"
                >
                  <div class="min-w-0 flex-1">
                    <div class="text-sm font-medium text-zinc-100">Containers</div>
                  </div>
                  <.icon
                    name="action.external_link"
                    class="h-4 w-4 shrink-0 text-zinc-500 transition-colors group-hover:text-brand-400"
                  />
                </.link>
              </li>
              <li>
                <.link
                  href={~p"/docs/kubernetes"}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="group -mx-3 flex items-center gap-4 rounded-lg px-3 py-3.5 transition hover:bg-white/[0.04]"
                >
                  <div class="min-w-0 flex-1">
                    <div class="text-sm font-medium text-zinc-100">Kubernetes</div>
                  </div>
                  <.icon
                    name="action.external_link"
                    class="h-4 w-4 shrink-0 text-zinc-500 transition-colors group-hover:text-brand-400"
                  />
                </.link>
              </li>
              <li>
                <.link
                  href={~p"/docs/nomad"}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="group -mx-3 flex items-center gap-4 rounded-lg px-3 py-3.5 transition hover:bg-white/[0.04]"
                >
                  <div class="min-w-0 flex-1">
                    <div class="text-sm font-medium text-zinc-100">Nomad</div>
                  </div>
                  <.icon
                    name="action.external_link"
                    class="h-4 w-4 shrink-0 text-zinc-500 transition-colors group-hover:text-brand-400"
                  />
                </.link>
              </li>
              <li>
                <.link
                  href={~p"/docs/autoscaling-fleets"}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="group -mx-3 flex items-center gap-4 rounded-lg px-3 py-3.5 transition hover:bg-white/[0.04]"
                >
                  <div class="min-w-0 flex-1">
                    <div class="text-sm font-medium text-zinc-100">Autoscaling fleets</div>
                  </div>
                  <.icon
                    name="action.external_link"
                    class="h-4 w-4 shrink-0 text-zinc-500 transition-colors group-hover:text-brand-400"
                  />
                </.link>
              </li>
            </ul>
          </section>
        </aside>
      </div>
    </div>
    """
  end

  @doc """
  "A runner is offline" notice — a `state.offline` block whose colour
  encodes SEVERITY, the one place that convention lives so it can't drift:

    * `:info` (zinc) — informational, nothing's wrong (e.g. "you can still
      dispatch; the run queues until it reconnects").
    * `:caution` (amber) — this run/action may be affected.
    * `:critical` (rose) — the whole fleet is down; nothing can dispatch.

      <.offline_notice severity={:caution} title="Queued — runner offline">
        Waiting for {name} to reconnect before this run can dispatch.
        <:action><.link navigate={~p"/app/\#{@current_account}/runners"}>View runners</.link></:action>
      </.offline_notice>
  """
  attr :severity, :atom, default: :caution, values: [:info, :caution, :critical]
  attr :title, :string, required: true
  attr :class, :string, default: nil
  slot :inner_block, required: true
  slot :action

  # `:info` is a posture FACT (dispatch still works) — the naked note grammar,
  # per §8.1's callout-vs-note line; caution/critical are interruptions that
  # earn the box.
  def offline_notice(%{severity: :info} = assigns) do
    ~H"""
    <.status_note icon="state.offline" tone={:neutral} title={@title} class={@class}>
      {render_slot(@inner_block)}
    </.status_note>
    """
  end

  def offline_notice(assigns) do
    assigns = assign(assigns, :tone, offline_tone(assigns.severity))

    ~H"""
    <.callout tone={@tone} icon="state.offline" title={@title} class={@class}>
      {render_slot(@inner_block)}
      <:action :if={@action != []}>{render_slot(@action)}</:action>
    </.callout>
    """
  end

  # The severity → tone convention this wrapper exists to encode: caution
  # names an affected run/action; critical means the whole fleet is down.
  # (`:info` never reaches here — it renders as the naked note above.)
  defp offline_tone(:caution), do: :amber

  defp offline_tone(:critical), do: :rose

  @doc """
  Risk pill — used on action descriptors. Colours mirror the runner's
  declared risk level (`low|medium|high|critical`); takes the risk as a
  string (pack-manifest data) or an Ecto.Enum atom (catalog rows). The
  severity lexicon rides the shared `<.tooltip>`, so an approver deciding on a
  phone or by keyboard reads what "HIGH" means — a stored risk we have no
  lexicon entry for renders the bare pill rather than an empty bubble.

  Two forms, because the shared width is a property of a COLUMN of peers, not
  of the pill itself (§7.41). `:track` takes a fixed width sized to CRITICAL,
  its longest tier, so pills stacked in one visual column align on both edges
  instead of ragging by label length. `:inline` — the default — is content-
  sized at the house inline-chip metrics, so a pill riding an identity or meta
  line stays proportionate to the text beside it instead of ballooning.

      <.risk_pill id={"approval-risk-\#{request.id}"} risk={risk} />
      <.risk_pill id={"runner-action-\#{id}-risk"} risk={risk} variant={:track} />
  """
  attr :risk, :any, required: true

  attr :id, :string,
    default: nil,
    doc: "unique tooltip id — pass a per-row id where the pill repeats on one page"

  attr :variant, :atom,
    default: :inline,
    values: [:inline, :track],
    doc: "`:track` where pills form a column of peer verdicts that must share one width"

  attr :class, :string, default: nil

  def risk_pill(assigns) do
    risk = to_string(assigns.risk)
    assigns = assigns |> assign(:risk, risk) |> assign(:meaning, risk_meaning(risk))

    ~H"""
    <.tooltip :if={@meaning} id={@id} text={@meaning} class={@class}>
      <.risk_pill_face risk={@risk} variant={@variant} />
    </.tooltip>
    <.risk_pill_face
      :if={is_nil(@meaning)}
      risk={@risk}
      variant={@variant}
      class={@class}
    />
    """
  end

  attr :risk, :string, required: true
  attr :variant, :atom, required: true, values: [:inline, :track]
  attr :class, :string, default: nil

  defp risk_pill_face(assigns) do
    ~H"""
    <span class={[
      "rounded-sm font-semibold uppercase tracking-wider ring-1 ring-inset",
      risk_pill_geometry(@variant),
      risk_classes(@risk),
      @class
    ]}>
      {@risk}
    </span>
    """
  end

  # The column's width, not the pill's: `:track` is sized to CRITICAL so peers
  # stacked in one column share both edges; `:inline` matches `<.chip upcase>`,
  # the house metrics for a tag riding a line of text.
  defp risk_pill_geometry(:track),
    do: "w-[5.25rem] flex-none px-2 py-0.5 text-center text-xs"

  defp risk_pill_geometry(:inline), do: "whitespace-nowrap px-1.5 py-0.5 text-[10px]"

  # The severity scale spelled out, so a non-expert approver knows what
  # "HIGH" means and that CRITICAL is above it (the lexicon a single word can't carry).
  defp risk_meaning("low"), do: "Low: read-only or trivially reversible"

  defp risk_meaning("medium"), do: "Medium: changes state, easily reversible"

  defp risk_meaning("high"), do: "High: can disrupt service"

  defp risk_meaning("critical"), do: "Critical: data loss or irreversible"

  defp risk_meaning(_), do: nil

  # Risk is a SEVERITY ramp, not a policy outcome: low is the quiet neutral floor,
  # NOT brand-green — green means "the gate allowed this", and a risk tier has had
  # no decision. So it climbs neutral → amber → rose → deeper-rose.
  defp risk_classes("low"), do: "bg-zinc-500/10 text-zinc-300 ring-zinc-500/30"

  defp risk_classes("medium"), do: "bg-amber-500/10 text-amber-300 ring-amber-500/30"

  defp risk_classes("high"), do: "bg-rose-500/10 text-rose-300 ring-rose-500/30"

  defp risk_classes("critical"), do: "bg-rose-600/15 text-rose-200 ring-rose-500/40"

  defp risk_classes(_), do: "bg-zinc-500/10 text-zinc-300 ring-zinc-500/30"

  @doc """
  "expires in 3h" badge for a held approval request, rendered from the
  lifecycle facts `Approvals.request_facts/2` projects — this component reads
  no clock, so every row of one page agrees about a deadline. Amber when under
  two hours remain so an approver can triage by urgency (the requester's run
  auto-cancels at expiry). Renders nothing without an expiry.

      <.approval_expiry
        id={"expiry-\#{@request.id}"}
        expires_at={@facts.expires_at}
        expired?={@facts.expired?}
        expires_in_seconds={@facts.expires_in_seconds}
      />
  """
  attr :expires_at, :any, default: nil
  # Required, not defaulted: what a deadline MEANS is Approvals' to decide, so a
  # caller that forgets these facts must fail to compile rather than render a
  # silently never-expired badge.
  attr :expired?, :boolean, required: true
  # Seconds left on the deadline, clamped at 0 by Approvals — the urgency tone
  # reads from this rather than diffing the timestamp here.
  attr :expires_in_seconds, :integer, required: true
  attr :class, :string, default: nil

  attr :id, :string,
    default: nil,
    doc:
      "Row-stable id threaded to the inner <.local_time> for list rows (e.g. id={\"expiry-\#{request.id}\"})."

  # tabular-nums: the relative countdown ticks live, so its digits must not
  # change the badge's width under it.
  def approval_expiry(assigns) do
    ~H"""
    <%!-- The consequence rides the shared tooltip, not a hover-only title: the
         approver who most needs "expires and won't run" is the one triaging the
         queue on a phone. Its bubble id is derived from the row id the inner
         <.local_time> already owns, so the two never collide. --%>
    <.tooltip
      :if={@expires_at}
      id={@id && "#{@id}-consequence"}
      text={expiry_meaning(@expired?)}
      class={[
        "items-center gap-1 text-xs tabular-nums",
        expiry_class(@expires_in_seconds),
        @class
      ]}
    >
      <%!-- Past tense once it's lapsed ("expired 2m ago") so an at-the-wire
           approval isn't an ambiguous static "expires just now"; {" "} is a
           literal space HEEx won't trim. The LocalTime hook carries the absolute
           time on hover. --%>
      <.icon name="state.expiry" class="h-3 w-3" />
      {if @expired?, do: "expired", else: "expires"}{" "}<TimeHelpers.local_time
        id={@id}
        value={@expires_at}
        mode={:relative}
      />
    </.tooltip>
    """
  end

  defp expiry_meaning(true),
    do: "Expired without a decision. The action won't run."

  defp expiry_meaning(false),
    do: "If no one decides by then, the request expires and the action won't run."

  # Under two hours left → amber: an approval lapsing soon needs to stand out
  # in the queue. At or past the deadline (the sweeper hasn't cancelled it yet)
  # is moot, not urgent — keep it muted.
  defp expiry_class(seconds) when is_integer(seconds) and seconds > 0 and seconds <= 7200,
    do: "text-amber-400"

  defp expiry_class(_seconds), do: "text-zinc-400"

  @doc """
  A bounded, static preview of the command and tail output for an action run.
  The optional command must be the runner-reported redacted command; callers
  never reconstruct it from arguments. Pass events in chronological order
  (oldest→newest). Earlier output is omitted once `max_chars` is reached.
  """
  attr :command, :string, default: nil
  attr :command_truncated?, :boolean, default: false
  attr :events, :list, required: true
  attr :max_chars, :integer, default: 32_000
  attr :class, :string, default: nil

  def output_preview(assigns) do
    {rows, output_truncated?} = bounded_output_rows(assigns.events, assigns.max_chars)

    assigns =
      assigns
      |> assign(:rows, rows)
      |> assign(:output_truncated?, output_truncated?)

    ~H"""
    <pre
      :if={is_binary(@command) or @rows != [] or @output_truncated?}
      tabindex="0"
      aria-label="Command and output"
      class={[
        "overflow-auto whitespace-pre font-mono text-xs leading-relaxed text-zinc-300 [font-variant-ligatures:none]",
        @class
      ]}
    ><span :if={is_binary(@command)}><span class="select-none text-zinc-500">$ </span>{@command}<span :if={@command_truncated?} class="text-zinc-500"> …</span>
    </span><span :if={@output_truncated?} class="text-zinc-400">… earlier output omitted …
    </span><span :for={row <- @rows} class={row.stream == "stderr" && "text-rose-300"}>{row.chunk}</span></pre>
    """
  end

  defp bounded_output_rows(events, max_chars) do
    {rows, _remaining, truncated?} =
      events
      |> Enum.reverse()
      |> Enum.reduce({[], max(max_chars, 0), false}, fn event, {rows, remaining, truncated?} ->
        chunk = event_chunk(event)
        clipped? = Map.get(event, :preview_truncated?, false)

        cond do
          chunk == "" ->
            {rows, if(clipped?, do: 0, else: remaining), truncated? or clipped?}

          remaining == 0 ->
            {rows, remaining, true}

          String.length(chunk) <= remaining ->
            row = %{stream: event.stream, chunk: chunk}
            # Older rows precede the missing bytes, so cannot extend this tail.
            remaining = if clipped?, do: 0, else: remaining - String.length(chunk)
            {[row | rows], remaining, truncated? or clipped?}

          true ->
            row = %{stream: event.stream, chunk: String.slice(chunk, -remaining, remaining)}
            {[row | rows], 0, true}
        end
      end)

    {rows, truncated?}
  end

  # "1 runner on this page is" / "3 runners on this page are" — the count-scoped,
  # number-agreed subject for a list-level runner upgrade notice.
  defp runner_count_phrase(1), do: "1 runner on this page is"

  defp runner_count_phrase(count), do: "#{count} runners on this page are"

  defp agent_count_label(1), do: "agent"

  defp agent_count_label(_count), do: "agents"

  @doc "How an SSO identity reached the account, as the word shown beside its provider."
  def provisioned_via_label(:scim), do: "SCIM"
  def provisioned_via_label(:oidc_jit), do: "SSO"
  def provisioned_via_label(:oidc_link), do: "Linked"
  def provisioned_via_label(:manual), do: "Linked"
  def provisioned_via_label(_), do: "Unknown"

  @doc "Explain the identity's origin, not its current sync status."
  def provisioned_via_tooltip(:scim),
    do: "Your identity provider added this member through directory sync (SCIM)."

  def provisioned_via_tooltip(:oidc_jit),
    do: "Added automatically on their first sign-in with this identity provider."

  def provisioned_via_tooltip(:oidc_link),
    do: "This member linked their existing account by signing in with this identity provider."

  def provisioned_via_tooltip(:manual),
    do: "An administrator approved this member's connection to the identity provider."

  def provisioned_via_tooltip(_),
    do: "How this member connected to the identity provider wasn't recorded."
end
