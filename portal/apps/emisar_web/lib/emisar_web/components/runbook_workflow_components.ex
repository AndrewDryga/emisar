defmodule EmisarWeb.RunbookWorkflowComponents do
  @moduledoc false

  use EmisarWeb, :html
  alias Emisar.Runbooks
  alias EmisarWeb.RunbookEditorCatalog

  @max_target_refs Runbooks.definition_limit!(:max_target_refs_per_step)
  defp max_target_refs, do: @max_target_refs

  @doc "Returns the human runner name from a frozen runner reference."
  def runner_name(ref) when is_binary(ref) do
    ref
    |> String.split("~", parts: 2)
    |> List.first()
  end

  def runner_name(_ref), do: "Unknown runner"

  attr :executions, :list, required: true
  attr :load_error?, :boolean, default: false
  attr :current_account, :map, required: true
  attr :runbook, :map, default: nil
  attr :show_runbook?, :boolean, default: false

  @doc """
  Renders a compact recent-run list for a runbook parent surface. With
  `show_runbook?`, every execution carries its loaded runbook
  (`Runbooks.list_executions/2` joins it).
  """
  def recent_executions(assigns) do
    ~H"""
    <%!-- "No executions yet." from a failed read tells an operator this runbook has
         never executed. --%>
    <.empty_state
      :if={@load_error?}
      variant={:hint}
      tone={:danger}
      icon="state.warning"
      title="Couldn't load recent executions"
    >
      Refresh the page to try again.
    </.empty_state>
    <p
      :if={not @load_error? and @executions == []}
      class="text-sm leading-6 text-zinc-400"
    >
      No executions yet.
    </p>
    <ul :if={not @load_error? and @executions != []} class="divide-y divide-zinc-800/70">
      <li :for={execution <- @executions}>
        <% runbook = if @show_runbook?, do: execution.runbook, else: @runbook %>
        <% attribution = execution_attribution(execution) %>
        <.link
          navigate={~p"/app/#{@current_account}/runbooks/#{runbook.id}/runs/#{execution.id}"}
          class="-mx-2 block rounded-md px-2 py-3 hover:bg-white/[0.04]"
        >
          <div class="flex items-start justify-between gap-3">
            <span class="min-w-0">
              <span :if={@show_runbook?} class="block truncate text-sm font-medium text-zinc-200">
                {runbook.title}
              </span>
              <span class={[
                "block truncate text-xs text-zinc-400",
                @show_runbook? && "mt-0.5"
              ]}>
                {execution.reason}
              </span>
            </span>
            <.status_badge status={execution.status} class="shrink-0" />
          </div>
          <span class="mt-1 block truncate text-[11px] text-zinc-400">
            <.local_time value={execution.inserted_at} mode={:relative} />
            <span :if={attribution}>· {attribution}</span>
          </span>
        </.link>
      </li>
    </ul>
    """
  end

  # "by <who> via <agent>" — the domain owns who/via
  # (Runbooks.execution_who_via/1); this only words the sentence, mirroring
  # the dashboard digest row. A missing segment is dropped, not dashed.
  defp execution_attribution(execution) do
    case Runbooks.execution_who_via(execution) do
      {nil, nil} -> nil
      {who, nil} -> "by #{who}"
      {nil, via} -> "via #{via}"
      {who, via} -> "by #{who} via #{via}"
    end
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :checked, :boolean, required: true
  attr :disabled, :boolean, default: false

  @doc "Renders a compact positive-state authoring checkbox."
  def qualifier_checkbox(assigns) do
    ~H"""
    <.checkbox
      name={@name}
      value="true"
      unchecked_value="false"
      checked={@checked}
      label={@label}
      tone={:neutral}
      disabled={@disabled}
      class="relative flex min-h-8 w-full items-center gap-2 rounded-lg px-2 py-1.5 text-sm leading-5 text-zinc-300 ring-1 ring-inset ring-zinc-800 after:absolute after:inset-x-0 after:-inset-y-1 after:content-['']"
    />
    """
  end

  attr :arguments, :map, required: true
  attr :class, :string, default: nil

  @doc "Renders visible frozen arguments as a compact decision-ready list."
  def argument_list(assigns) do
    assigns = assign(assigns, :rows, Enum.sort_by(assigns.arguments, &elem(&1, 0)))

    ~H"""
    <div :if={@rows != []} class={@class}>
      <p class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
        Arguments
      </p>
      <dl class="mt-1 divide-y divide-zinc-800/60">
        <div
          :for={{name, value} <- @rows}
          class="grid gap-1 py-1.5 text-xs sm:grid-cols-[8rem_minmax(0,1fr)] sm:gap-3"
        >
          <dt class="break-all font-mono text-zinc-400">{name}</dt>
          <dd class="min-w-0 break-words font-mono text-zinc-200">
            {argument_value(value)}
          </dd>
        </div>
      </dl>
    </div>
    """
  end

  attr :stage, :map, required: true
  attr :items, :list, required: true
  attr :item_count, :integer, default: nil
  attr :id, :string, default: nil

  @doc "Renders one frozen runbook stage with the shared plan-row grammar."
  def plan_stage(assigns) do
    assigns =
      assigns
      |> assign(:visible_item_count, assigns.item_count || length(assigns.items))
      |> assign(:tip_prefix, assigns.id || "plan-stage-#{assigns.stage["id"]}")

    ~H"""
    <section id={@id} class="border-t border-zinc-800/70 pt-5">
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h3 class="text-sm font-semibold text-zinc-100">{@stage["title"]}</h3>
          <p class="mt-1 text-xs text-zinc-400">{stage_mode_phrase(@stage)}</p>
        </div>
        <span class="text-xs tabular-nums text-zinc-400">
          {@visible_item_count} {if @visible_item_count == 1, do: "item", else: "items"}
        </span>
      </div>

      <.steps
        variant={:plan}
        marker={if @stage["mode"] == "parallel", do: :parallel, else: :number}
        class="mt-3"
      >
        <:step :for={{item, index} <- Enum.with_index(@items)}>
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-2">
              <span class="font-mono text-sm text-zinc-100">{item["action"]}</span>
              <%!-- The step's own name rides with the action it runs, as it does
                    in the editor: a later step binds to `<id>.<output>`, so it is
                    identity, not addressing. --%>
              <span :if={item["step_id"]} class="text-zinc-500">·</span>
              <span :if={item["step_id"]} class="font-mono text-xs text-zinc-400">
                {item["step_id"]}
              </span>
              <.risk_pill
                :if={item["risk"]}
                id={"#{@tip_prefix}-item-#{index}-risk"}
                risk={item["risk"]}
              />
            </div>
            <%!-- No leading glyph, matching the editor's target line: a runner
                  name says what it is, so an arrow would label nothing. --%>
            <p class="mt-1 text-xs text-zinc-300">
              {runner_name(item["runner_ref"])}
              <span :if={item["target_group"]} class="text-zinc-400">
                · selected from {item["target_group"]}
              </span>
            </p>
            <.argument_list
              arguments={item["args"] || %{}}
              class="mt-3"
            />
          </div>
        </:step>
      </.steps>
    </section>
    """
  end

  defp argument_value(%{"from_output" => ref}), do: "From #{ref}"
  defp argument_value(value) when is_binary(value), do: value
  defp argument_value(value) when is_boolean(value) or is_number(value), do: to_string(value)
  defp argument_value(nil), do: "null"
  defp argument_value(value), do: Jason.encode!(value)

  defp available_output_refs(draft, stage_index) do
    draft["stages"]
    |> Enum.take(stage_index)
    |> Enum.flat_map(fn stage ->
      Enum.flat_map(stage["steps"], fn step ->
        Enum.map(step["outputs"], &"#{step["id"]}.#{&1["id"]}")
      end)
    end)
    |> Enum.reject(&String.ends_with?(&1, "."))
  end

  defp reference_options("input", draft, _stage_index),
    do: Enum.map(draft["inputs"], &{&1["id"], &1["id"]})

  defp reference_options("output", draft, stage_index),
    do: Enum.map(available_output_refs(draft, stage_index), &{&1, &1})

  defp argument_summary(argument) do
    requirement = if argument["required"] == "true", do: "Required", else: "Optional"
    "#{requirement} #{argument_type_label(argument["type"])}"
  end

  defp argument_type_label("boolean"), do: "true or false value"
  defp argument_type_label("duration"), do: "duration"
  defp argument_type_label("integer"), do: "whole number"
  defp argument_type_label("integer_array"), do: "list of whole numbers"
  defp argument_type_label("json"), do: "JSON value"
  defp argument_type_label("number"), do: "number"
  defp argument_type_label("path"), do: "file path"
  defp argument_type_label("string"), do: "text value"
  defp argument_type_label("string_array"), do: "list of text values"
  defp argument_type_label(_type), do: "value"

  defp argument_source_options(%{"required" => "true", "sensitive" => "true"}),
    do: [{"Input", "input"}, {"Earlier-stage output", "output"}]

  defp argument_source_options(%{"required" => "true"}),
    do: [{"Fixed value", "literal"}, {"Input", "input"}, {"Earlier-stage output", "output"}]

  defp argument_source_options(%{"sensitive" => "true"}),
    do: [{"Leave unset", "omit"}, {"Input", "input"}, {"Earlier-stage output", "output"}]

  defp argument_source_options(_argument),
    do: [
      {"Leave unset", "omit"},
      {"Fixed value", "literal"},
      {"Input", "input"},
      {"Earlier-stage output", "output"}
    ]

  # An unnamed row falls back to its position, the way a run-time input card
  # does — the ordinal is the only name it has yet.
  defp stage_card_title(stage, index), do: card_title(stage["id"], "Stage #{index + 1}")
  defp step_card_title(step, index), do: card_title(step["id"], "Step #{index + 1}")

  defp card_title(id, fallback) do
    case String.trim(id) do
      "" -> fallback
      id -> id
    end
  end

  # The run surface's stage phrasing, so a stage describes itself the same way
  # before and after it runs.
  defp stage_mode_phrase(%{"mode" => "parallel"} = stage),
    do: "parallel · up to #{stage["max_parallel"]} at once"

  defp stage_mode_phrase(_stage), do: "sequential"

  defp populated_step?(step) do
    String.trim(step["action"] || "") != "" or step["target_refs"] != [] or step["args"] != [] or
      step["outputs"] != [] or step["success"] != []
  end

  defp populated_stage?(stage), do: Enum.any?(stage["steps"], &populated_step?/1)

  attr :stage, :map, required: true
  attr :stage_index, :integer, required: true
  attr :total_stages, :integer, required: true
  attr :draft, :map, required: true
  attr :catalog, :map, required: true
  attr :catalog_generation, :integer, required: true
  attr :open_panels, :any, required: true
  attr :definition_issues, :list, required: true
  attr :read_only?, :boolean, required: true

  def stage_editor(assigns) do
    ~H"""
    <article
      id={"runbook-stage-#{@stage_index}"}
      class="rounded-2xl border border-zinc-800 p-5 sm:p-6"
    >
      <%!-- Named like a run-time input card: the identifier the operator gave
            it leads, and the ordinal it happens to sit at follows. --%>
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0">
          <h3 class="truncate font-mono text-sm font-medium text-zinc-200">
            {stage_card_title(@stage, @stage_index)}
          </h3>
          <p class="mt-1 text-xs text-zinc-400">
            Stage {@stage_index + 1} · {stage_mode_phrase(@stage)}
          </p>
        </div>
        <div class="flex items-center gap-1">
          <.icon_button
            icon="action.move_up"
            label="Move stage up"
            phx-click="move_stage"
            phx-value-index={@stage_index}
            phx-value-direction="up"
            disabled={@read_only? or @stage_index == 0}
          />
          <.icon_button
            icon="action.move_down"
            label="Move stage down"
            phx-click="move_stage"
            phx-value-index={@stage_index}
            phx-value-direction="down"
            disabled={@read_only? or @stage_index == @total_stages - 1}
          />
          <.icon_button
            icon="action.delete"
            label="Remove stage"
            phx-click={
              if populated_stage?(@stage),
                do: open_confirm("remove-stage-#{@stage_index}-confirm"),
                else: JS.push("remove_stage", value: %{index: @stage_index})
            }
            disabled={@read_only?}
          />
          <.confirm_dialog
            :if={not @read_only? and populated_stage?(@stage)}
            id={"remove-stage-#{@stage_index}-confirm"}
            title="Remove this stage?"
            confirm_label="Remove stage"
            on_confirm={
              JS.push("remove_stage", value: %{index: @stage_index})
              |> close_confirm("remove-stage-#{@stage_index}-confirm")
            }
          >
            <:body>
              Removes stage {@stage_index + 1} with every step in it. Everything
              entered in those steps is discarded.
            </:body>
          </.confirm_dialog>
        </div>
      </div>

      <div
        id={"runbook-stage-#{@stage_index}-overview"}
        class="mt-4 grid items-end gap-3 sm:grid-cols-2 xl:grid-cols-[9rem_minmax(0,1fr)_10rem_11rem]"
      >
        <.input
          name={"draft[stages][#{@stage_index}][id]"}
          value={@stage["id"]}
          label="Stage ID"
          label_variant={:eyebrow}
          disabled={@read_only?}
          class="font-mono"
        />
        <.input
          name={"draft[stages][#{@stage_index}][title]"}
          value={@stage["title"]}
          label="Title"
          label_variant={:eyebrow}
          disabled={@read_only?}
        />
        <.input
          type="select"
          name={"draft[stages][#{@stage_index}][mode]"}
          value={@stage["mode"]}
          label="Execution order"
          label_variant={:eyebrow}
          disabled={@read_only?}
          options={[{"Sequential", "sequential"}, {"Parallel", "parallel"}]}
        />
        <.input
          :if={@stage["mode"] == "parallel"}
          type="number"
          min="1"
          max="16"
          name={"draft[stages][#{@stage_index}][max_parallel]"}
          value={@stage["max_parallel"]}
          label="Max parallel actions"
          label_variant={:eyebrow}
          disabled={@read_only?}
        />
      </div>

      <%!-- The same ordered-work list the run surface uses, so an authored step
            reads as the plan row it becomes. --%>
      <.steps
        variant={:plan}
        marker={if @stage["mode"] == "parallel", do: :parallel, else: :number}
        class="mt-6"
      >
        <:step
          :for={{step, step_index} <- Enum.with_index(@stage["steps"])}
          boxed={step["collapsed"] != "true"}
        >
          <.step_editor
            step={step}
            step_index={step_index}
            total_steps={length(@stage["steps"])}
            stage_index={@stage_index}
            draft={@draft}
            catalog={@catalog}
            catalog_generation={@catalog_generation}
            open_panels={@open_panels}
            definition_issues={@definition_issues}
            read_only?={@read_only?}
          />
        </:step>
      </.steps>

      <.add_row
        label="Add step"
        class="mt-6"
        phx-click="add_step"
        phx-value-stage={@stage_index}
        disabled={@read_only?}
      />
    </article>
    """
  end

  attr :step, :map, required: true
  attr :step_index, :integer, required: true
  attr :total_steps, :integer, required: true
  attr :stage_index, :integer, required: true
  attr :draft, :map, required: true
  attr :catalog, :map, required: true
  attr :catalog_generation, :integer, required: true
  attr :open_panels, :any, required: true
  attr :definition_issues, :list, required: true
  attr :read_only?, :boolean, required: true

  defp step_editor(assigns) do
    choice = RunbookEditorCatalog.action_value(assigns.step["pack_id"], assigns.step["action"])

    assigns =
      assigns
      |> assign(:action_choice, choice)
      |> assign(
        :risk,
        RunbookEditorCatalog.risk(
          assigns.catalog,
          assigns.step["target_refs"],
          assigns.step["target_selection"],
          assigns.step["pack_id"],
          assigns.step["action"]
        )
      )
      |> assign(:collapsed?, assigns.step["collapsed"] == "true")
      |> assign(
        :issue_count,
        step_issue_count(assigns.definition_issues, assigns.stage_index, assigns.step_index)
      )
      |> assign_step_pickers()

    ~H"""
    <%!-- Expanded, a step is a form several screens tall, and the list's hairline
          is far too quiet to say where one ends and the next begins — so the ROW
          takes the dashed enclosure the policies editor already uses for exactly
          that (`<:step boxed>`), which also hands the fields back the rail's
          width. Collapsed, it is a one-line summary that reads as a list row on
          its own, and a box per row would be chrome the content never asked
          for. --%>
    <section id={"runbook-stage-#{@stage_index}-step-#{@step_index}"} class="min-w-0 flex-1">
      <%!-- The run surface's item head: identity left, controls right — here the
            identity is what the step WILL run, so it leads only while collapsed;
            expanded, the fields below own every one of those facts. --%>
      <%!-- The identity is a title over a subtitle, so the controls center on that
            block as a unit — the card-header pattern. `items-start` left them
            riding the top of the row, a line above the name they act on. --%>
      <div class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center">
        <div class="min-w-0">
          <.step_summary
            :if={@collapsed?}
            step={@step}
            stage_index={@stage_index}
            step_index={@step_index}
            catalog={@catalog}
            risk={@risk}
            issue_count={@issue_count}
          />
          <%!-- Expanded, the same naming: the step's own identifier over the
                position a parallel marker cannot show. --%>
          <div :if={not @collapsed?}>
            <p class="truncate font-mono text-sm font-medium text-zinc-200">
              {step_card_title(@step, @step_index)}
            </p>
            <p class="mt-1 text-xs text-zinc-400">Step {@step_index + 1}</p>
          </div>
        </div>
        <div class="flex items-center gap-1 sm:justify-end">
          <.button
            type="button"
            variant={:secondary}
            size={:sm}
            phx-click="toggle_step"
            phx-value-stage={@stage_index}
            phx-value-step={@step_index}
            aria-expanded={to_string(not @collapsed?)}
            aria-controls={"runbook-stage-#{@stage_index}-step-#{@step_index}-form"}
            class="mr-1"
          >
            {step_toggle_label(@collapsed?, @read_only?)}
          </.button>
          <.icon_button
            icon="action.move_up"
            label="Move step up"
            phx-click="move_step"
            phx-value-stage={@stage_index}
            phx-value-step={@step_index}
            phx-value-direction="up"
            disabled={@read_only? or @step_index == 0}
          />
          <.icon_button
            icon="action.move_down"
            label="Move step down"
            phx-click="move_step"
            phx-value-stage={@stage_index}
            phx-value-step={@step_index}
            phx-value-direction="down"
            disabled={@read_only? or @step_index == @total_steps - 1}
          />
          <.icon_button
            icon="action.delete"
            label="Remove step"
            phx-click={
              if populated_step?(@step),
                do: open_confirm("remove-step-#{@stage_index}-#{@step_index}-confirm"),
                else: JS.push("remove_step", value: %{stage: @stage_index, step: @step_index})
            }
            disabled={@read_only?}
          />
          <.confirm_dialog
            :if={not @read_only? and populated_step?(@step)}
            id={"remove-step-#{@stage_index}-#{@step_index}-confirm"}
            title="Remove this step?"
            confirm_label="Remove step"
            on_confirm={
              JS.push("remove_step", value: %{stage: @stage_index, step: @step_index})
              |> close_confirm("remove-step-#{@stage_index}-#{@step_index}-confirm")
            }
          >
            <:body>
              Removes step {@step_index + 1} of stage {@stage_index + 1}.
              Everything entered on it is discarded.
            </:body>
          </.confirm_dialog>
        </div>
      </div>

      <input
        type="hidden"
        name={"draft[stages][#{@stage_index}][steps][#{@step_index}][collapsed]"}
        value={@step["collapsed"]}
      />

      <.step_details
        :if={@collapsed?}
        step={@step}
        stage_index={@stage_index}
        step_index={@step_index}
      />

      <%!-- Hidden, not removed: every authored value keeps a live input, so a
            later change anywhere in the form still posts the whole draft. --%>
      <div
        id={"runbook-stage-#{@stage_index}-step-#{@step_index}-form"}
        class={@collapsed? && "hidden"}
      >
        <div
          id={"runbook-stage-#{@stage_index}-step-#{@step_index}-overview"}
          class="mt-5 grid grid-cols-1 gap-4 xl:grid-cols-[9rem_minmax(0,1fr)_minmax(0,1fr)] xl:items-end"
        >
          <.input
            name={"draft[stages][#{@stage_index}][steps][#{@step_index}][id]"}
            value={@step["id"]}
            label="Step ID"
            label_variant={:eyebrow}
            disabled={@read_only?}
            class="font-mono"
          />

          <.target_picker
            step={@step}
            stage_index={@stage_index}
            step_index={@step_index}
            catalog={@catalog}
            options={@target_options}
            read_only?={@read_only?}
          />

          <div class="min-w-0">
            <div class="flex min-h-5 items-center justify-between gap-2">
              <.label variant={:eyebrow}>Action</.label>
              <.tooltip
                :if={@action_error?}
                id={"runbook-stage-#{@stage_index}-step-#{@step_index}-action-error"}
                text="This action is not available on every selected runner. Choose another action or update the targets."
                placement={:bottom}
                align={:right}
                class="shrink-0"
              >
                <.icon name="state.error" class="h-4 w-4 text-rose-300" />
              </.tooltip>
            </div>
            <.searchable_select
              id={@action_picker_id}
              name={"draft[stages][#{@stage_index}][steps][#{@step_index}][action_choice]"}
              value={@action_choice}
              selected_label={@action_selected_label}
              groups={@action_groups}
              source={@action_pool_id}
              on_open={
                JS.push("load_action_pool",
                  value: %{
                    stage: @stage_index,
                    step: @step_index,
                    source: @action_pool_id
                  }
                )
              }
              blank_label={if @step["target_refs"] == [], do: nil, else: "Choose action…"}
              disabled={@read_only? or not @targets_resolved?}
              class="mt-2"
              aria_label="Action"
            />
          </div>
        </div>

        <.bindings_editor
          step={@step}
          stage_index={@stage_index}
          step_index={@step_index}
          draft={@draft}
          read_only?={@read_only?}
        />
        <.outputs_editor
          step={@step}
          stage_index={@stage_index}
          step_index={@step_index}
          read_only?={@read_only?}
        />
        <.success_editor
          step={@step}
          stage_index={@stage_index}
          step_index={@step_index}
          read_only?={@read_only?}
        />
        <.wait_editor
          wait={@step["wait"]}
          risk={@risk}
          has_conditions?={@step["success"] != []}
          definition_issues={@definition_issues}
          stage_index={@stage_index}
          step_index={@step_index}
          open_panels={@open_panels}
          read_only?={@read_only?}
        />
      </div>
    </section>
    """
  end

  attr :step, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :catalog, :map, required: true
  attr :risk, :any, required: true
  attr :issue_count, :integer, required: true

  # The run surface's item head, one state earlier: the same action · risk line
  # over the same `→ target · step` meta, reading what the step is configured to
  # do instead of what it did.
  defp step_summary(assigns) do
    refs = assigns.step["target_refs"] || []
    selection = assigns.step["target_selection"] || "all"

    assigns = assign(assigns, :targets, summary_targets(assigns.catalog, refs, selection))

    ~H"""
    <div id={"runbook-stage-#{@stage_index}-step-#{@step_index}-summary"} class="min-w-0">
      <div class="flex flex-wrap items-center gap-2">
        <span :if={@step["action"] != ""} class="font-mono text-sm text-zinc-100">
          {@step["action"]}
        </span>
        <span :if={@step["action"] == ""} class="text-sm text-zinc-400">No action chosen</span>
        <%!-- The step's own name rides with the action it runs — a later step
              binds to `<id>.<output>`, so it is identity, not addressing. The
              separator keeps two mono identifiers from reading as one. --%>
        <span :if={@step["id"] != ""} class="text-zinc-500">·</span>
        <span :if={@step["id"] != ""} class="font-mono text-xs text-zinc-400">{@step["id"]}</span>
        <.risk_pill
          :if={@risk}
          id={"runbook-stage-#{@stage_index}-step-#{@step_index}-risk"}
          risk={@risk}
        />
        <span
          :if={@issue_count > 0}
          class="inline-flex items-center gap-1 text-[11px] font-medium text-rose-300"
        >
          <.icon name="state.error" class="h-3.5 w-3.5" />
          {@issue_count} {if @issue_count == 1, do: "issue", else: "issues"}
        </span>
      </div>
      <%!-- No leading glyph: this line belongs to the action above the way every
            fact below belongs to the step — by sitting there. A target phrase
            names what it is, so an arrow would label nothing.

            Flex gaps, not markup whitespace: HEEx turns the newline between two
            spans into a rendered space, which stacked with the separator's own
            space into a visible gutter. --%>
      <p class="mt-1 flex flex-wrap items-center gap-x-1.5 gap-y-1 text-xs">
        <span :for={target <- @targets} class="inline-flex items-center gap-1.5">
          <%!-- Between phrases, not before the first: two sentences sharing a
                line need a separator, but a glyph at the head would label a
                phrase that already names itself. --%>
          <span :if={target.index > 0} class="text-zinc-500">·</span>
          <span class={if(target.available?, do: "text-zinc-300", else: "text-rose-300")}>
            {target.label}
          </span>
        </span>
      </p>
    </div>
    """
  end

  attr :step, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true

  # The run surface's item details, one state earlier: the same wait strip and
  # eyebrow-over-`<.kv>` fact groups, carrying what each row will produce.
  defp step_details(assigns) do
    assigns =
      assigns
      |> assign(:arguments, summary_argument_rows(assigns.step))
      |> assign(:arguments_note, summary_argument_note(assigns.step["args"]))
      |> assign(:outputs, summary_output_rows(assigns.step))
      |> assign(:conditions, summary_condition_rows(assigns.step))
      |> assign(:wait, summary_wait_note(assigns.step["wait"]))

    ~H"""
    <div id={"runbook-stage-#{@stage_index}-step-#{@step_index}-details"} class="min-w-0">
      <%!-- One label column for the whole step, so a name sits beside its value
            and every name still lines up down the card. A `justify-between`
            fact row would fling `From run-time input config_path` to a far edge
            an operator has to track back from. --%>
      <dl class="mt-3 grid grid-cols-[max-content_minmax(0,1fr)] gap-x-6 gap-y-1 text-xs">
        <.summary_group :if={@arguments != [] or @arguments_note} label="Arguments">
          <p :if={@arguments == []} class="text-zinc-400">{@arguments_note}</p>
          <.summary_pairs rows={@arguments} />
        </.summary_group>

        <.summary_group :if={@outputs != []} label="Outputs">
          <.summary_pairs rows={@outputs} />
        </.summary_group>

        <.summary_group :if={@conditions != []} label="Conditions">
          <.summary_pairs rows={@conditions} />
        </.summary_group>

        <.summary_group :if={@wait} label="Wait">
          <p class="text-zinc-300">{@wait}</p>
        </.summary_group>
      </dl>
    </div>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  @doc """
  One named group in a step's fact grid (`grid-cols-[max-content_minmax(0,1fr)]`)
  — shared by the plan and the execution result, so a step reads the same before
  and after it runs. Its `<dt>`/`<dd>` are direct children of that grid, so every
  group name shares one column — the `<.kv layout={:grid}>` contract.
  """
  def summary_group(assigns) do
    ~H"""
    <dt class="text-zinc-400">{@label}</dt>
    <dd class="min-w-0">{render_slot(@inner_block)}</dd>
    """
  end

  attr :rows, :list, required: true, doc: "{name, [text: …, code: …]} pairs"

  @doc """
  Name/value pairs inside a `summary_group/1`, in a second `max-content` column
  so several pairs line up with each other, not just with the group name. Each
  value is `[text: …, code: …]` segments: code reads like the name it belongs
  to, joining words recede.
  """
  def summary_pairs(assigns) do
    ~H"""
    <div class="grid grid-cols-[max-content_minmax(0,1fr)] gap-x-2 gap-y-1">
      <%!-- `contents` keeps each pair's two spans as direct grid children, so
            the columns span every row. --%>
      <div :for={{name, segments} <- @rows} class="contents">
        <span class="font-mono text-zinc-300">{name}</span>
        <span class="flex min-w-0 flex-wrap items-baseline gap-x-1.5">
          <.fact_segment :for={{kind, value} <- segments} kind={kind} value={value} />
        </span>
      </div>
    </div>
    """
  end

  attr :kind, :atom, required: true
  attr :value, :string, required: true

  # One tone rule across every fact: a value the operator typed or chose reads
  # like the name it belongs to; the words joining them recede.
  defp fact_segment(%{kind: :code} = assigns) do
    ~H|<span class="min-w-0 break-all font-mono text-zinc-300">{@value}</span>|
  end

  defp fact_segment(assigns) do
    ~H|<span class="text-zinc-400">{@value}</span>|
  end

  defp step_toggle_label(true, true), do: "Show"
  defp step_toggle_label(false, true), do: "Hide"
  defp step_toggle_label(true, false), do: "Edit"
  defp step_toggle_label(false, false), do: "Collapse"

  defp step_issue_count(issues, stage_index, step_index) do
    base = "/stages/#{stage_index}/steps/#{step_index}"

    Enum.count(issues, &step_issue?(&1.path, base))
  end

  defp step_issue?(path, base), do: path == base or String.starts_with?(path, base <> "/")

  # Each ref says in words how far it reaches and whether it still resolves — a
  # per-ref fact a trailing count cannot give. Scope dots said the same thing in
  # four accent pips, which read as decoration next to the phrase they replaced.
  defp summary_targets(catalog, [], _selection) do
    [%{index: 0, label: empty_target_selection_label(catalog), available?: true}]
  end

  defp summary_targets(catalog, refs, selection) do
    refs
    |> Enum.with_index()
    |> Enum.map(fn {ref, index} ->
      available? = RunbookEditorCatalog.target_available?(catalog, ref)
      phrase = target_phrase(catalog, ref, selection)

      label =
        case {available?, ref} do
          {true, _ref} -> phrase
          {false, "group:" <> group} -> "No runners available in #{group}"
          {false, _ref} -> "#{phrase} (unavailable)"
        end

      %{
        index: index,
        label: label,
        available?: available?
      }
    end)
  end

  # The group reads exactly as it was named — the picker, the roster, and the run
  # surface all show `edge-web`, so upcasing it here spelled one identifier two
  # ways, in a caps-at-body-size texture that matched no other label on the card.
  #
  # An exact runner needs no phrase: its name already says it reaches one host,
  # and `Runner web-01` would only restate the column it sits in.
  defp target_phrase(_catalog, "group:" <> group, "random_one"),
    do: "One random runner in #{group}"

  defp target_phrase(_catalog, "group:" <> group, _selection),
    do: "All available runners in #{group}"

  defp target_phrase(catalog, ref, selection),
    do: RunbookEditorCatalog.target_label(catalog, ref, selection)

  defp summary_argument_rows(step) do
    step["args"]
    |> Enum.reject(&(&1["source"] == "omit"))
    |> Enum.map(&{&1["name"], summary_argument_value(&1)})
  end

  defp summary_argument_note([]), do: nil
  defp summary_argument_note(_arguments), do: "none set"

  # A row reads as one sentence — `file from run-time input config_path` — so a
  # value phrase continues its name in lower case. Only a proper noun keeps its
  # capital (`JSON Pointer`).
  defp summary_argument_value(%{"source" => "input", "ref" => ref}),
    do: [text: "from run-time input", code: ref]

  defp summary_argument_value(%{"source" => "output", "ref" => ref}),
    do: [text: "from step output", code: ref]

  defp summary_argument_value(%{"value" => ""}), do: [text: "not set"]
  defp summary_argument_value(argument), do: [text: "set to", code: argument["value"]]

  defp summary_output_rows(step) do
    Enum.map(step["outputs"], &{&1["id"], summary_output_value(&1)})
  end

  defp summary_output_value(output),
    do: extractor_phrase(output) ++ output_sensitivity(output)

  # Each phrase says what the extractor actually produces: a JSON Pointer reads
  # a value (and structured output accepts no other kind, so naming it adds
  # nothing), `contains` yields a yes/no, `grep` yields matching lines, and a
  # regex yields its capture.
  defp extractor_phrase(%{"extract_type" => "contains"} = output),
    do: [text: "whether #{source_phrase(output)} contains", code: output["expression"]]

  defp extractor_phrase(%{"extract_type" => "grep"} = output),
    do: [text: "lines in #{source_phrase(output)} containing", code: output["expression"]]

  defp extractor_phrase(%{"extract_type" => "regex", "capture" => capture} = output)
       when capture not in ["", "0"],
       do: [
         text: "capture #{capture} of",
         code: output["expression"],
         text: "in #{source_phrase(output)}"
       ]

  defp extractor_phrase(%{"extract_type" => "regex"} = output),
    do: [text: "what", code: output["expression"], text: "matches in #{source_phrase(output)}"]

  defp extractor_phrase(output),
    do: [text: "from #{source_phrase(output)} at", code: output["expression"]]

  defp output_sensitivity(%{"sensitive" => "true"}), do: [text: "(sensitive)"]
  defp output_sensitivity(_output), do: []

  # The output names the row, so its assertion completes the sentence. The run
  # surface says `healthy · equals` because its right column is a verdict badge;
  # here the value follows, so the operator's own words take grammatical glue.
  defp summary_condition_rows(step) do
    Enum.map(step["success"], &{&1["output"], summary_condition_value(&1)})
  end

  defp summary_condition_value(condition),
    do: [text: operator_phrase(condition["operator"]), code: condition["value"]]

  @doc "The plain-words phrase for a success-condition operator."
  def operator_phrase("equals"), do: "equals"
  def operator_phrase("not_equals"), do: "is not equal to"
  def operator_phrase("greater_than"), do: "is greater than"
  def operator_phrase("greater_than_or_equal"), do: "is greater than or equal to"
  def operator_phrase("less_than"), do: "is less than"
  def operator_phrase("less_than_or_equal"), do: "is less than or equal to"
  def operator_phrase("contains"), do: "contains"
  def operator_phrase("one_of"), do: "is one of"
  def operator_phrase("matches"), do: "matches regex"
  def operator_phrase(operator), do: String.replace(operator, "_", " ")

  defp summary_wait_note(%{"enabled" => "true"} = wait) do
    "repeat every #{wait["interval_seconds"]}s, " <>
      "for up to #{wait["max_attempts"]} attempts or #{wait["timeout_seconds"]}s"
  end

  defp summary_wait_note(_wait), do: nil

  defp source_phrase(%{"source" => "structured_output"}), do: "stdout"
  defp source_phrase(%{"source" => source}), do: source

  # Keep a saved validated-stdout binding intact when the form posts unchanged.
  # It is a representation of stdout, not a third stream for the user to choose.
  defp output_source_options(%{"source" => "structured_output"}),
    do: [{"stdout", "structured_output"}, {"stderr", "stderr"}]

  defp output_source_options(_output), do: [{"stdout", "stdout"}, {"stderr", "stderr"}]

  # A collapsed step renders a summary line plus its hidden live inputs — the
  # values post, but no picker is reachable, so it pays for NO option catalog:
  # not the per-step option lists, not the shared pool, not the availability
  # sweep. A 32-step review runbook opens with every step collapsed, and
  # computing pickers for all of them made the page's whole first render.
  defp assign_step_pickers(%{collapsed?: true} = assigns) do
    {_pack, action_id} = RunbookEditorCatalog.split_action_value(assigns.action_choice)

    assigns
    |> assign(:target_options, [])
    |> assign(:targets_resolved?, false)
    |> assign(:action_error?, false)
    |> assign(:action_groups, [])
    |> assign(:action_pool_id, nil)
    |> assign(:action_selected_label, action_id)
    |> assign(
      :action_picker_id,
      "runbook-stage-#{assigns.stage_index}-step-#{assigns.step_index}-action-collapsed"
    )
  end

  # The lazy shared pool carries the whole eligible catalog for this step's
  # target set. The initial picker ships only its stable pool id and per-step
  # delta: the saved-but-unavailable choice, when there is one.
  defp assign_step_pickers(assigns) do
    refs = assigns.step["target_refs"]
    selection = assigns.step["target_selection"]
    choice = assigns.action_choice

    targets_resolved? =
      RunbookEditorCatalog.targets_resolved?(assigns.catalog, refs, selection)

    extra_groups =
      RunbookEditorCatalog.unavailable_action_groups(assigns.catalog, refs, selection, choice)

    action_available? = choice != "" and extra_groups == []

    {_pack_id, action_id} = RunbookEditorCatalog.split_action_value(choice)

    selected_label =
      cond do
        choice == "" and refs == [] -> "Choose targets first"
        choice == "" -> "Choose action…"
        targets_resolved? and extra_groups != [] -> "Unavailable · #{action_id}"
        true -> action_id
      end

    pool_id = RunbookEditorCatalog.action_pool_id(refs, selection, assigns.catalog_generation)
    picker_key = :erlang.phash2({choice, pool_id, extra_groups})

    assigns
    |> assign(
      :target_options,
      RunbookEditorCatalog.target_options(assigns.catalog, refs, selection)
    )
    |> assign(:targets_resolved?, targets_resolved?)
    |> assign(:action_error?, targets_resolved? and choice != "" and not action_available?)
    |> assign(:action_groups, extra_groups)
    |> assign(:action_pool_id, pool_id)
    |> assign(:action_selected_label, selected_label)
    |> assign(
      :action_picker_id,
      "runbook-stage-#{assigns.stage_index}-step-#{assigns.step_index}-action-#{picker_key}"
    )
  end

  @doc """
  The one action-option pool requested by an open picker.

  The initial editor ships no catalog options. Opening a picker asks the
  LiveView for its current target set's pool, and every picker naming that same
  target-derived id can clone it without another copy.
  """
  attr :pool, :any, default: nil

  def action_pool(assigns) do
    ~H"""
    <.searchable_select_pool :if={@pool} id={@pool.id} groups={@pool.groups} />
    """
  end

  attr :step, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :catalog, :map, required: true
  attr :options, :list, required: true
  attr :read_only?, :boolean, required: true

  defp target_picker(assigns) do
    refs = assigns.step["target_refs"] || []
    selection = assigns.step["target_selection"] || "all"

    unavailable =
      Enum.count(refs, &(not RunbookEditorCatalog.target_available?(assigns.catalog, &1)))

    assigns =
      assigns
      |> assign(:refs, refs)
      |> assign(:selection, selection)
      |> assign(:unavailable, unavailable)
      |> assign(:label, target_selection_label(assigns.catalog, refs, selection, unavailable))
      |> assign(:title, target_selection_title(assigns.catalog, refs, selection, unavailable))
      |> assign(:option_groups, target_option_groups(assigns.options))
      |> assign(:searchable?, Enum.count(assigns.options, &(&1.kind != :group)) > 8)
      |> assign(
        :disabled?,
        assigns.read_only? or
          (refs == [] and RunbookEditorCatalog.targets_empty?(assigns.catalog))
      )

    ~H"""
    <div id={"runbook-stage-#{@stage_index}-step-#{@step_index}-targets"} class="min-w-0">
      <.label variant={:eyebrow}>Targets</.label>
      <input
        type="hidden"
        name={"draft[stages][#{@stage_index}][steps][#{@step_index}][target_selection]"}
        value={@selection}
      />

      <input
        :for={ref <- @refs}
        type="hidden"
        name={"draft[stages][#{@stage_index}][steps][#{@step_index}][target_refs][]"}
        value={ref}
      />

      <div
        :if={@disabled?}
        id={"runbook-stage-#{@stage_index}-step-#{@step_index}-target-trigger"}
        title={@title}
        aria-disabled="true"
        class={[
          "mt-2 flex min-h-10 w-full items-center justify-between gap-3 rounded-lg bg-zinc-900 px-3 py-2.5 text-sm ring-1 ring-inset",
          @unavailable == 0 && "text-zinc-500 ring-zinc-800",
          @unavailable > 0 && "text-rose-300 ring-rose-500/50"
        ]}
      >
        <span class="min-w-0 truncate">{@label}</span>
        <.icon name="action.select" class="h-5 w-5 shrink-0 text-zinc-500" />
      </div>

      <.dropdown
        :if={not @disabled?}
        id={"runbook-stage-#{@stage_index}-step-#{@step_index}-target-picker"}
        align={:left}
        panel_position={:flow_on_narrow}
        class="mt-2"
        summary_class={target_summary_class(@unavailable)}
        panel_class="z-40 mt-2 w-full min-w-0 overflow-hidden text-sm xl:min-w-[18rem]"
      >
        <:trigger>
          <span
            id={"runbook-stage-#{@stage_index}-step-#{@step_index}-target-trigger"}
            title={@title}
            class="flex min-w-0 flex-1 items-center justify-between gap-3"
          >
            <span class="min-w-0 truncate">{@label}</span>
            <.icon
              name="action.select"
              class="h-5 w-5 shrink-0 text-zinc-500 transition-transform group-open:rotate-180"
            />
          </span>
        </:trigger>

        <div
          id={"runbook-stage-#{@stage_index}-step-#{@step_index}-target-options"}
          phx-hook={if @searchable?, do: "FilterableList"}
        >
          <div :if={@searchable?} class="relative border-b border-zinc-800 bg-zinc-950">
            <.icon
              name="action.search"
              class="pointer-events-none absolute left-3 top-3 h-4 w-4 text-zinc-500"
            />
            <input
              type="search"
              data-filterable-search
              aria-label="Search targets"
              placeholder="Search runners or groups…"
              autocomplete="off"
              spellcheck="false"
              class="min-h-10 w-full border-0 bg-transparent py-2 pl-9 pr-3 text-sm text-zinc-200 placeholder:text-zinc-500 focus:ring-0"
            />
          </div>
          <div class="scrollbar-control max-h-64 overflow-y-auto overscroll-contain p-1">
            <section
              :for={group <- @option_groups}
              data-filterable-section
              data-filter-search={String.downcase(group.heading.label)}
            >
              <.target_choice
                option={group.heading}
                stage_index={@stage_index}
                step_index={@step_index}
                at_limit?={length(@refs) >= max_target_refs()}
              />
              <.target_choice
                :for={option <- group.options}
                option={option}
                stage_index={@stage_index}
                step_index={@step_index}
                at_limit?={length(@refs) >= max_target_refs()}
              />
            </section>
            <p
              :if={@searchable?}
              data-filterable-empty
              hidden
              class="px-3 py-5 text-center text-xs text-zinc-400"
            >
              No matching runners or groups.
            </p>
          </div>
        </div>
      </.dropdown>
    </div>
    """
  end

  attr :option, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :at_limit?, :boolean, required: true

  defp target_choice(%{option: %{kind: :group}} = assigns) do
    ~H"""
    <div
      data-target-group={@option.label}
      class="flex items-center justify-between gap-3 px-2.5 pb-1 pt-2.5"
    >
      <p class="truncate text-[10px] font-semibold uppercase tracking-wider text-zinc-400">
        {@option.label}
      </p>
      <p :if={@option[:online_count]} class="shrink-0 text-[11px] tabular-nums text-zinc-400">
        {@option.online_count} online
      </p>
    </div>
    """
  end

  defp target_choice(assigns) do
    selected? = assigns.option.selected
    unavailable? = Map.get(assigns.option, :unavailable, false)

    disabled? =
      not selected? and
        (assigns.option.disabled or
           (assigns.at_limit? and assigns.option.selection == "all"))

    assigns =
      assigns
      |> assign(:selected?, selected?)
      |> assign(:unavailable?, unavailable?)
      |> assign(:disabled?, disabled?)
      |> assign(:event, if(selected?, do: "remove_target", else: "add_target"))

    ~H"""
    <button
      type="button"
      phx-click={@event}
      phx-value-stage={@stage_index}
      phx-value-step={@step_index}
      phx-value-target={@option.value}
      phx-value-selection={@option.selection}
      data-target-kind={@option.kind}
      data-filterable-item
      data-filter-search={String.downcase("#{@option.label} #{@option[:description]}")}
      title={@option.label}
      disabled={@disabled?}
      class={[
        "flex min-h-10 w-full items-center gap-2 rounded-md px-2.5 py-1.5 text-left transition-colors",
        @selected? && "bg-white/[0.05] text-zinc-100 hover:bg-white/[0.08]",
        not @selected? && not @disabled? && "text-zinc-300 hover:bg-zinc-800",
        @disabled? && "cursor-not-allowed text-zinc-500 opacity-50"
      ]}
    >
      <span class="flex h-7 w-7 shrink-0 items-center justify-center rounded-sm bg-black/30 ring-1 ring-white/[0.07]">
        <.target_scope_icon kind={@option.kind} />
      </span>
      <span class="flex min-w-0 flex-1 items-baseline gap-2">
        <span class={[
          "truncate text-sm leading-5",
          @option[:description] in [nil, ""] && "min-w-0 flex-1",
          @option[:description] not in [nil, ""] && "max-w-[55%] shrink-0"
        ]}>
          {@option.label}
        </span>
        <span
          :if={@option[:description] not in [nil, ""]}
          class="min-w-0 truncate text-[11px] leading-4 text-zinc-400"
        >
          {@option.description}
        </span>
      </span>
      <span :if={@unavailable?} class="shrink-0 text-[10px] font-medium text-rose-300">
        Unavailable
      </span>
      <span :if={@selected?} class="flex h-5 w-5 shrink-0 items-center justify-center">
        <.icon name="state.selected" class="h-4 w-4 text-zinc-300" />
      </span>
    </button>
    """
  end

  attr :kind, :atom, required: true, values: [:group_all, :group_one, :runner]

  # Picker rows only. The step summary spells its scope out instead, so the
  # unavailable (rose) tone this once carried has no caller left.
  defp target_scope_icon(assigns) do
    {accent_dots, neutral_dots} =
      case assigns.kind do
        :group_all -> {4, 0}
        :group_one -> {1, 3}
        :runner -> {1, 0}
      end

    dots = List.duplicate(:accent, accent_dots) ++ List.duplicate(:neutral, neutral_dots)

    assigns =
      assigns
      |> assign(:accent_dots, accent_dots)
      |> assign(:neutral_dots, neutral_dots)
      |> assign(:dots, dots)

    ~H"""
    <span
      aria-hidden="true"
      data-target-scope-icon={@kind}
      data-accent-dots={@accent_dots}
      data-neutral-dots={@neutral_dots}
      class={[
        "h-4 w-4",
        @kind == :runner && "flex items-center justify-center",
        @kind != :runner && "grid grid-cols-2 place-content-center gap-1"
      ]}
    >
      <span
        :for={dot <- @dots}
        class={[
          "h-1.5 w-1.5 rounded-full",
          dot == :accent && "bg-brand-400",
          dot == :neutral && "bg-zinc-600"
        ]}
      ></span>
    </span>
    """
  end

  defp target_selection_label(catalog, [], _selection, _unavailable),
    do: empty_target_selection_label(catalog)

  defp target_selection_label(catalog, refs, selection, unavailable) do
    labels = Enum.map(refs, &target_preview_label(catalog, &1, selection))
    overflow = length(labels) - 2
    summary = labels |> Enum.take(2) |> Enum.join(", ")
    summary = if overflow > 0, do: "#{summary} +#{overflow}", else: summary

    if unavailable > 0, do: "#{summary} · #{unavailable} unavailable", else: summary
  end

  defp target_selection_title(catalog, [], _selection, _unavailable),
    do: empty_target_selection_label(catalog)

  defp target_selection_title(catalog, refs, selection, unavailable) do
    summary = Enum.map_join(refs, ", ", &target_preview_label(catalog, &1, selection))
    if unavailable > 0, do: "#{summary} · #{unavailable} unavailable", else: summary
  end

  defp empty_target_selection_label(catalog) do
    if RunbookEditorCatalog.targets_empty?(catalog),
      do: "No online runners available",
      else: "Choose runners or groups…"
  end

  defp target_preview_label(_catalog, "group:" <> group, "random_one"),
    do: "#{group} · one"

  defp target_preview_label(_catalog, "group:" <> group, _selection),
    do: "#{group} · all"

  defp target_preview_label(catalog, ref, selection),
    do: RunbookEditorCatalog.target_label(catalog, ref, selection)

  defp target_option_groups([]), do: []

  defp target_option_groups([%{kind: :group} = heading | rest]) do
    {options, remaining} = Enum.split_while(rest, &(&1.kind != :group))
    [%{heading: heading, options: options} | target_option_groups(remaining)]
  end

  defp target_summary_class(0) do
    "flex min-h-10 w-full items-center justify-between gap-3 rounded-lg bg-zinc-900 " <>
      "px-3 py-2.5 text-left text-sm text-zinc-100 ring-1 ring-inset ring-zinc-800 " <>
      "hover:ring-zinc-700 focus:ring-brand-500"
  end

  defp target_summary_class(_unavailable) do
    "flex min-h-10 w-full items-center justify-between gap-3 rounded-lg bg-zinc-900 " <>
      "px-3 py-2.5 text-left text-sm text-rose-300 ring-1 ring-inset ring-rose-500/50 " <>
      "focus:ring-rose-500"
  end

  attr :step, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :draft, :map, required: true
  attr :read_only?, :boolean, required: true

  defp bindings_editor(assigns) do
    ~H"""
    <div
      id={"runbook-stage-#{@stage_index}-step-#{@step_index}-arguments"}
      class="mt-6 border-t border-zinc-800/70 pt-5"
    >
      <p class="text-xs font-semibold text-zinc-200">Arguments</p>

      <p :if={@step["action"] == ""} class="mt-3 text-xs text-zinc-400">
        Choose an action to configure its arguments.
      </p>

      <p :if={@step["action"] != "" and @step["args"] == []} class="mt-3 text-xs text-zinc-400">
        This action has no arguments.
      </p>

      <div class="mt-3 space-y-3">
        <div
          :for={{argument, index} <- Enum.with_index(@step["args"])}
          class="rounded-xl bg-zinc-950/40 p-4 ring-1 ring-white/10"
        >
          <div>
            <h4 class="font-mono text-sm font-medium text-zinc-200">{argument["name"]}</h4>
            <p class="mt-1 text-xs text-zinc-400">{argument_summary(argument)}</p>
          </div>

          <input
            type="hidden"
            name={"draft[stages][#{@stage_index}][steps][#{@step_index}][args][#{index}][name]"}
            value={argument["name"]}
          />
          <input
            type="hidden"
            name={"draft[stages][#{@stage_index}][steps][#{@step_index}][args][#{index}][type]"}
            value={argument["type"]}
          />
          <input
            type="hidden"
            name={"draft[stages][#{@stage_index}][steps][#{@step_index}][args][#{index}][required]"}
            value={argument["required"]}
          />
          <input
            type="hidden"
            name={"draft[stages][#{@stage_index}][steps][#{@step_index}][args][#{index}][sensitive]"}
            value={argument["sensitive"]}
          />

          <div class={[
            "mt-4 grid gap-3",
            if(argument["source"] == "omit",
              do: "max-w-48",
              else: "sm:grid-cols-[11rem_minmax(0,1fr)]"
            )
          ]}>
            <.input
              size={:compact}
              type="select"
              name={"draft[stages][#{@stage_index}][steps][#{@step_index}][args][#{index}][source]"}
              value={argument["source"]}
              label="Use"
              label_variant={:eyebrow}
              aria-label={"#{argument["name"]} value source"}
              disabled={@read_only?}
              options={argument_source_options(argument)}
            />
            <.argument_value_input
              argument={argument}
              index={index}
              stage_index={@stage_index}
              step_index={@step_index}
              draft={@draft}
              read_only?={@read_only?}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :argument, :map, required: true
  attr :index, :integer, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :draft, :map, required: true
  attr :read_only?, :boolean, required: true

  defp argument_value_input(assigns) do
    name =
      "draft[stages][#{assigns.stage_index}][steps][#{assigns.step_index}]" <>
        "[args][#{assigns.index}]"

    assigns = assign(assigns, :name, name)

    ~H"""
    <div class={@argument["source"] == "omit" && "hidden"}>
      <input
        :if={@argument["source"] != "literal"}
        type="hidden"
        name={"#{@name}[value]"}
        value={@argument["value"]}
      />
      <input
        :if={@argument["source"] in ["literal", "omit"]}
        type="hidden"
        name={"#{@name}[ref]"}
        value={@argument["ref"]}
      />

      <.input
        :if={@argument["source"] == "literal" and @argument["type"] == "boolean"}
        size={:compact}
        type="select"
        name={"#{@name}[value]"}
        value={@argument["value"]}
        label="Value"
        label_variant={:eyebrow}
        aria-label={"#{@argument["name"]} fixed value"}
        disabled={@read_only?}
        prompt="Choose value"
        options={[{"False", "false"}, {"True", "true"}]}
      />
      <.input
        :if={@argument["source"] == "literal" and @argument["type"] in ["integer", "number"]}
        size={:compact}
        type="number"
        step={if @argument["type"] == "number", do: "any", else: "1"}
        name={"#{@name}[value]"}
        value={@argument["value"]}
        label="Value"
        label_variant={:eyebrow}
        aria-label={"#{@argument["name"]} fixed value"}
        disabled={@read_only?}
        placeholder="Value"
      />
      <.input
        :if={
          @argument["source"] == "literal" and
            @argument["type"] not in ["boolean", "integer", "number"]
        }
        size={:compact}
        name={"#{@name}[value]"}
        value={@argument["value"]}
        label="Value"
        label_variant={:eyebrow}
        aria-label={"#{@argument["name"]} fixed value"}
        placeholder={
          if @argument["type"] in ["string_array", "integer_array"],
            do: "JSON array",
            else: "Value"
        }
        disabled={@read_only?}
        class={if @argument["type"] in ["string_array", "integer_array"], do: "font-mono text-xs"}
      />
      <.input
        :if={@argument["source"] in ["input", "output"]}
        size={:compact}
        type="select"
        name={"#{@name}[ref]"}
        value={@argument["ref"]}
        label={if @argument["source"] == "input", do: "Input", else: "Earlier-stage output"}
        label_variant={:eyebrow}
        aria-label={"#{@argument["name"]} reference"}
        disabled={@read_only?}
        options={reference_options(@argument["source"], @draft, @stage_index)}
        prompt="Choose value"
      />
    </div>
    """
  end

  attr :step, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :read_only?, :boolean, required: true

  defp outputs_editor(assigns) do
    ~H"""
    <div
      id={"runbook-stage-#{@stage_index}-step-#{@step_index}-outputs"}
      class="mt-6 border-t border-zinc-800/70 pt-5"
    >
      <div>
        <p class="text-xs font-semibold text-zinc-200">Extracted outputs</p>
        <p class="mt-0.5 text-[11px] text-zinc-400">
          Extract values from this action's output to check its result or use in later stages.
        </p>
      </div>

      <p :if={@read_only? and @step["outputs"] == []} class="mt-3 text-xs text-zinc-400">
        No extracted outputs.
      </p>

      <div class="mt-3 space-y-3">
        <div
          :for={{output, index} <- Enum.with_index(@step["outputs"])}
          id={"runbook-stage-#{@stage_index}-step-#{@step_index}-output-#{index}"}
          class="@container rounded-lg border border-zinc-800/70 p-4"
        >
          <div class="flex items-center justify-between gap-3">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
              Output {index + 1}
            </span>
            <.icon_button
              icon="action.delete"
              label="Remove output"
              phx-click="remove_output"
              phx-value-stage={@stage_index}
              phx-value-step={@step_index}
              phx-value-index={index}
              disabled={@read_only?}
            />
          </div>

          <div class="mt-4 space-y-4">
            <div
              id={"runbook-stage-#{@stage_index}-step-#{@step_index}-output-#{index}-identity"}
              class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_9rem] sm:items-end"
            >
              <.input
                size={:compact}
                name={"draft[stages][#{@stage_index}][steps][#{@step_index}][outputs][#{index}][id]"}
                value={output["id"]}
                label="Output ID"
                label_variant={:eyebrow}
                aria-label={"Output #{index + 1} ID"}
                placeholder="status"
                disabled={@read_only?}
                class="font-mono"
              />
              <.qualifier_checkbox
                name={"draft[stages][#{@stage_index}][steps][#{@step_index}][outputs][#{index}][sensitive]"}
                label="Sensitive"
                checked={output["sensitive"] == "true"}
                disabled={@read_only?}
              />
            </div>

            <div
              id={"runbook-stage-#{@stage_index}-step-#{@step_index}-output-#{index}-extractor"}
              class={[
                "grid items-end gap-3 @md:grid-cols-2",
                if(output["extract_type"] == "regex",
                  do: "@2xl:grid-cols-[12rem_12rem_minmax(0,1fr)_7rem]",
                  else: "@2xl:grid-cols-[12rem_12rem_minmax(0,1fr)]"
                )
              ]}
            >
              <.input
                size={:compact}
                type="select"
                name={"draft[stages][#{@stage_index}][steps][#{@step_index}][outputs][#{index}][source]"}
                value={output["source"]}
                label="Read from"
                label_variant={:eyebrow}
                aria-label={"Output #{index + 1} source"}
                disabled={@read_only?}
                options={output_source_options(output)}
              />
              <.input
                size={:compact}
                type="select"
                name={"draft[stages][#{@stage_index}][steps][#{@step_index}][outputs][#{index}][extract_type]"}
                value={output["extract_type"]}
                label="Extract with"
                label_variant={:eyebrow}
                aria-label={"Output #{index + 1} extractor"}
                disabled={@read_only?}
                options={[
                  {"JSON Pointer", "json_pointer"},
                  {"Contains", "contains"},
                  {"Grep", "grep"},
                  {"Regex", "regex"}
                ]}
              />
              <.input
                size={:compact}
                name={"draft[stages][#{@stage_index}][steps][#{@step_index}][outputs][#{index}][expression]"}
                value={output["expression"]}
                label="Expression"
                label_variant={:eyebrow}
                aria-label={"Output #{index + 1} expression"}
                placeholder={
                  if output["extract_type"] == "json_pointer", do: "/status", else: "pattern"
                }
                disabled={@read_only?}
                class="font-mono"
              />
              <.input
                :if={output["extract_type"] == "regex"}
                size={:compact}
                name={"draft[stages][#{@stage_index}][steps][#{@step_index}][outputs][#{index}][capture]"}
                value={output["capture"]}
                label="Capture group"
                label_variant={:eyebrow}
                aria-label={"Output #{index + 1} regex capture"}
                placeholder="0"
                disabled={@read_only?}
                class="font-mono"
              />
            </div>
          </div>
        </div>
      </div>
      <.add_row
        label="Add output"
        class="mt-3"
        phx-click="add_output"
        phx-value-stage={@stage_index}
        phx-value-step={@step_index}
        disabled={@read_only?}
      />
    </div>
    """
  end

  attr :step, :map, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :read_only?, :boolean, required: true

  defp success_editor(assigns) do
    ~H"""
    <div
      id={"runbook-stage-#{@stage_index}-step-#{@step_index}-success"}
      class="mt-6 border-t border-zinc-800/70 pt-5"
    >
      <div>
        <p class="text-xs font-semibold text-zinc-200">Success conditions</p>
        <p class="mt-0.5 text-[11px] text-zinc-400">
          Check this step's extracted outputs. Every condition must pass for the step to succeed.
        </p>
      </div>

      <p :if={@step["outputs"] == []} class="mt-3 text-xs text-zinc-400">
        Add an extracted output before adding a success condition.
      </p>
      <p :if={@step["outputs"] != [] and @step["success"] == []} class="mt-3 text-xs text-zinc-400">
        The step succeeds if the action succeeds.
      </p>

      <div class="mt-3 space-y-3">
        <div
          :for={{condition, index} <- Enum.with_index(@step["success"])}
          id={"runbook-stage-#{@stage_index}-step-#{@step_index}-condition-#{index}"}
          class="rounded-lg border border-zinc-800/70 p-4"
        >
          <div class="flex items-center justify-between gap-3">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
              Condition {index + 1}
            </span>
            <.icon_button
              icon="action.delete"
              label="Remove condition"
              phx-click="remove_success"
              phx-value-stage={@stage_index}
              phx-value-step={@step_index}
              phx-value-index={index}
              disabled={@read_only?}
            />
          </div>
          <div
            id={"runbook-stage-#{@stage_index}-step-#{@step_index}-condition-#{index}-controls"}
            class="mt-4 grid gap-3 lg:grid-cols-[minmax(0,1fr)_13rem_minmax(0,1.5fr)]"
          >
            <.input
              size={:compact}
              type="select"
              name={"draft[stages][#{@stage_index}][steps][#{@step_index}][success][#{index}][output]"}
              value={condition["output"]}
              label="Output"
              label_variant={:eyebrow}
              aria-label={"Condition #{index + 1} output"}
              disabled={@read_only?}
              prompt="Choose output"
              options={Enum.map(@step["outputs"], &{&1["id"], &1["id"]})}
            />
            <.input
              size={:compact}
              type="select"
              name={"draft[stages][#{@stage_index}][steps][#{@step_index}][success][#{index}][operator]"}
              value={condition["operator"]}
              label="Must be"
              label_variant={:eyebrow}
              aria-label={"Condition #{index + 1} operator"}
              disabled={@read_only?}
              options={[
                {"Equals", "equals"},
                {"Not equal", "not_equals"},
                {"Greater than", "greater_than"},
                {"Greater than or equal", "greater_than_or_equal"},
                {"Less than", "less_than"},
                {"Less than or equal", "less_than_or_equal"},
                {"Contains", "contains"},
                {"One of", "one_of"},
                {"Matches regex", "matches"}
              ]}
            />
            <.input
              size={:compact}
              name={"draft[stages][#{@stage_index}][steps][#{@step_index}][success][#{index}][value]"}
              value={condition["value"]}
              label="Expected JSON value"
              label_variant={:eyebrow}
              aria-label={"Condition #{index + 1} JSON value"}
              placeholder="Enter a JSON value"
              disabled={@read_only?}
              class="font-mono"
            />
          </div>
        </div>
      </div>
      <.add_row
        label="Add condition"
        class="mt-3"
        phx-click="add_success"
        phx-value-stage={@stage_index}
        phx-value-step={@step_index}
        disabled={@read_only? or @step["outputs"] == []}
      />
    </div>
    """
  end

  attr :wait, :map, required: true
  attr :risk, :any, required: true
  attr :has_conditions?, :boolean, required: true
  attr :definition_issues, :list, required: true
  attr :stage_index, :integer, required: true
  attr :step_index, :integer, required: true
  attr :open_panels, :any, required: true
  attr :read_only?, :boolean, required: true

  defp wait_editor(assigns) do
    key = "wait-#{assigns.stage_index}-#{assigns.step_index}"
    path = "/stages/#{assigns.stage_index}/steps/#{assigns.step_index}/wait"

    assigns =
      assigns
      |> assign(:panel_key, key)
      |> assign(
        :invalid_limits?,
        Enum.any?(assigns.definition_issues, &step_issue?(&1.path, path))
      )

    ~H"""
    <div
      id={"runbook-stage-#{@stage_index}-step-#{@step_index}-wait"}
      class="mt-6 border-t border-zinc-800/70 pt-5"
    >
      <.panel_toggle
        panel_key={@panel_key}
        open?={MapSet.member?(@open_panels, @panel_key)}
        label="When conditions aren't met"
        hint={if @wait["enabled"] == "true", do: "Repeat action", else: "Stop execution"}
      />
      <p
        id={"runbook-stage-#{@stage_index}-step-#{@step_index}-wait-help"}
        class="mt-2 text-[11px] text-zinc-400"
      >
        <%= cond do %>
          <% @wait["enabled"] != "true" and not @has_conditions? -> %>
            This action runs once.
          <% @wait["enabled"] != "true" -> %>
            Stop execution if a condition fails.
          <% is_nil(@risk) -> %>
            Choose an available low-risk action to configure repeats.
          <% @risk != "low" -> %>
            This {@risk}-risk action cannot repeat. Choose Stop execution or a low-risk action.
          <% not @has_conditions? -> %>
            Add a success condition to use repeats.
          <% @invalid_limits? -> %>
            Enter valid repeat limits.
          <% true -> %>
            Repeat every {@wait["interval_seconds"]} seconds until conditions pass, for up to {@wait[
              "max_attempts"
            ]} attempts or {@wait["timeout_seconds"]} seconds.
            If the action fails, the execution stops.
        <% end %>
      </p>
      <%!-- Hidden, not removed: a closed panel that dropped its inputs let the
            next change anywhere in the form reset an authored wait policy. --%>
      <%!-- Fractions, not rem floors: four hard minimums needed 756px inside a
            step column that measures 717px at 1440, so `Maximum observations`
            was clipped off the right edge. --%>
      <div
        id={"runbook-stage-#{@stage_index}-step-#{@step_index}-wait-controls"}
        class={[
          "mt-4 grid gap-3 lg:grid-cols-[minmax(0,2fr)_minmax(0,1fr)_minmax(0,1fr)_minmax(0,1.3fr)]",
          not MapSet.member?(@open_panels, @panel_key) && "hidden"
        ]}
      >
        <.input
          size={:compact}
          type="select"
          name={"draft[stages][#{@stage_index}][steps][#{@step_index}][wait][enabled]"}
          value={@wait["enabled"]}
          label="When conditions aren't met"
          label_variant={:eyebrow}
          disabled={@read_only?}
          options={[{"Stop execution", "false"}, {"Repeat action", "true"}]}
        />
        <.input
          :if={@wait["enabled"] == "true"}
          size={:compact}
          type="number"
          min="5"
          max="3600"
          name={"draft[stages][#{@stage_index}][steps][#{@step_index}][wait][interval_seconds]"}
          value={@wait["interval_seconds"]}
          label="Interval (seconds)"
          label_variant={:eyebrow}
          disabled={@read_only?}
          class="tabular-nums"
        />
        <.input
          :if={@wait["enabled"] == "true"}
          size={:compact}
          type="number"
          min="5"
          max="86400"
          name={"draft[stages][#{@stage_index}][steps][#{@step_index}][wait][timeout_seconds]"}
          value={@wait["timeout_seconds"]}
          label="Timeout (seconds)"
          label_variant={:eyebrow}
          disabled={@read_only?}
          class="tabular-nums"
        />
        <.input
          :if={@wait["enabled"] == "true"}
          size={:compact}
          type="number"
          min="2"
          max="100"
          step="1"
          name={"draft[stages][#{@stage_index}][steps][#{@step_index}][wait][max_attempts]"}
          value={@wait["max_attempts"]}
          label="Maximum attempts"
          label_variant={:eyebrow}
          disabled={@read_only?}
          class="tabular-nums"
        />
      </div>
    </div>
    """
  end

  attr :panel_key, :string, required: true
  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :open?, :boolean, required: true

  defp panel_toggle(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="toggle_panel"
      phx-value-key={@panel_key}
      aria-expanded={to_string(@open?)}
      class="inline-flex w-full items-center gap-1.5 text-left text-xs font-medium text-zinc-400 hover:text-zinc-200"
    >
      <.icon
        name="action.disclose"
        class={
          "h-3.5 w-3.5 shrink-0 transition-transform motion-reduce:transition-none" <>
            if(@open?, do: " rotate-0", else: " -rotate-90")
        }
      />
      <span>{@label}</span>
      <span :if={@hint} class="ml-auto font-normal text-zinc-400">{@hint}</span>
    </button>
    """
  end
end
