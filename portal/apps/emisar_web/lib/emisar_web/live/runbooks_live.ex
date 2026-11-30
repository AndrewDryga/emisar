defmodule EmisarWeb.RunbooksLive do
  @moduledoc """
  Paginated list of the account's runbooks — one row each. The live release
  rides the Run button's label, and waiting unpublished changes are a quiet
  amber dot with a tooltip. Every row links to the editor; a runbook with a
  live release also gets the Run button that opens its dispatch form.
  """
  use EmisarWeb, :live_view
  alias Emisar.{Runbooks, Runs}
  alias EmisarWeb.{LiveTable, RunbookWorkflowComponents}

  # The executions rail pages on its own URL keys, so its cursor and the
  # runbooks list's never reset each other.
  @executions_prefix "executions_"
  @executions_min_page_size 5

  def mount(_params, _session, socket) do
    if connected?(socket) do
      Runbooks.subscribe_account_runbooks(socket.assigns.current_account.id)
      # Execution transitions keep the "Recent executions" rail's statuses live.
      Runbooks.subscribe_account_executions(socket.assigns.current_account.id)
    end

    {:ok, assign(socket, :page_title, "Runbooks")}
  end

  # IL-18: the dead render shows `<.loading_state />`, so the family list, its
  # risk/target batches, and the recent-executions read were paid twice per
  # first paint.
  def handle_params(params, _uri, socket) do
    if connected?(socket) do
      {:noreply, load(socket, params)}
    else
      {:noreply, prepare_disconnected(socket, params)}
    end
  end

  defp prepare_disconnected(socket, params) do
    socket
    |> assign(:runbooks, [])
    |> assign(:runbook_risk, %{})
    |> assign(:metadata, empty_page())
    |> assign(:filter_params, params)
    |> assign(:filters, Runbooks.runbook_filters())
    |> assign(:load_error?, false)
    |> assign(:recent_executions, [])
    |> assign(:recent_executions_metadata, empty_page())
    |> assign(:recent_executions_error?, false)
  end

  def handle_event("filter", params, socket) do
    {:noreply,
     LiveTable.apply_filter(socket, ~p"/app/#{socket.assigns.current_account}/runbooks", params)}
  end

  def handle_info({:list_changed, :runbook, _event_type, _id}, socket),
    do: {:noreply, load(socket, socket.assigns[:filter_params] || %{})}

  # An execution's item settlements arrive in bursts, and the rail needs only
  # its current page's statuses, so the rail alone reloads once per burst.
  def handle_info({:list_changed, :runbook_execution, _event_type, _id}, socket),
    do: {:noreply, LiveTable.schedule_reload(socket, :reload_recent_executions)}

  def handle_info(:reload_recent_executions, socket) do
    {:noreply,
     socket
     |> LiveTable.reload_drained()
     |> load_recent_executions(socket.assigns[:filter_params] || %{})}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp load(socket, params) do
    filters = Runbooks.runbook_filters()
    opts = LiveTable.params_to_opts(params, filters)

    socket =
      case Runbooks.list_runbooks(socket.assigns.current_subject, opts) do
        {:ok, list, meta} ->
          socket
          |> assign(:runbooks, list)
          |> assign(:runbook_risk, resolve_max_risks(list, socket.assigns.current_subject))
          |> assign(:metadata, meta)
          |> assign(:filter_params, params)
          |> assign(:filters, filters)
          |> assign(:load_error?, false)

        # A clean reload can fail too (e.g. a tightened list permission) — flag it
        # so the list says "couldn't load" instead of a silent empty list.
        {:error, _} when map_size(params) == 0 ->
          socket
          |> assign(:runbooks, [])
          |> assign(:runbook_risk, %{})
          |> assign(:metadata, empty_page())
          |> assign(:filter_params, params)
          |> assign(:filters, filters)
          |> assign(:load_error?, true)

        # Bad filter/page params from a hand-edited URL — retry once, clean.
        {:error, _} ->
          load(socket, %{})
      end

    load_recent_executions(socket, socket.assigns.filter_params)
  end

  defp load_recent_executions(socket, params) do
    page =
      params
      |> LiveTable.params_to_opts([], prefix: @executions_prefix)
      |> Keyword.fetch!(:page)

    opts = [page: Keyword.put(page, :limit, executions_page_size(socket.assigns.runbooks))]

    case Runbooks.list_executions(socket.assigns.current_subject, opts) do
      {:ok, executions, metadata} ->
        socket
        |> assign(:recent_executions, executions)
        |> assign(:recent_executions_metadata, metadata)
        |> assign(:recent_executions_error?, false)

      # A hand-edited rail cursor — retry once from the first page.
      {:error, _reason} when page != [] ->
        load_recent_executions(
          socket,
          Map.drop(params, ["#{@executions_prefix}after", "#{@executions_prefix}before"])
        )

      {:error, _reason} ->
        socket
        |> assign(:recent_executions, [])
        |> assign(:recent_executions_metadata, empty_page())
        |> assign(:recent_executions_error?, true)
    end
  end

  defp empty_page, do: %Emisar.Repo.Paginator.Metadata{count: 0, limit: 0}

  defp executions_prefix, do: @executions_prefix

  # The rail stays a short digest: five rows, growing only as far as the
  # runbooks list beside it, so neither column leaves a gap under itself. An
  # execution row is a little taller than a runbook row, and the rail adds its
  # "How runbooks work" note and its pager, so three fewer rows end level.
  defp executions_page_size(runbooks),
    do: max(@executions_min_page_size, length(runbooks) - 3)

  # `%{runbook_id => most-severe step risk}` for the whole page in ONE read. A
  # runbook with any step the catalog can't resolve is nil there, so its row
  # shows no pill rather than a false low.
  defp resolve_max_risks(runbooks, subject) do
    case Runbooks.risk_by_runbooks(runbooks, subject) do
      {:ok, risk_by_runbook} -> risk_by_runbook
      {:error, _reason} -> %{}
    end
  end

  def render(assigns) do
    ~H"""
    <.console_shell
      chrome={@shell_chrome}
      current_membership={@current_membership}
      current_subject={@current_subject}
      current_account={@current_account}
      section={:runbooks}
      width={:table}
    >
      <:title>Runbooks</:title>
      <:actions :if={Runbooks.subject_can_author_runbooks?(@current_subject)}>
        <.button
          navigate={~p"/app/#{@current_account}/runbooks/import"}
          variant={:secondary}
          size={:md}
          icon="action.upload"
        >
          Import runbook
        </.button>
        <.button navigate={~p"/app/#{@current_account}/runbooks/new"} size={:md} icon="action.add">
          New runbook
        </.button>
      </:actions>

      <.page_intro>
        A runbook combines actions into a repeatable procedure across your runners. Build and
        publish a workflow, then run it yourself or through an AI agent.
        <.doc_link href={~p"/docs/runbooks"}>Runbook docs</.doc_link>
      </.page_intro>

      <div class="grid min-w-0 gap-x-12 gap-y-10 xl:grid-cols-[minmax(0,1fr)_20rem]">
        <main id="runbooks-primary" class="min-w-0">
          <%!-- Account-empty (create CTA) only when there's genuinely nothing AND no
               filter is narrowing — otherwise a 0-match filter (e.g. ?state=draft)
               would hide the filter bar and trap the operator. With a filter active,
               the live_table renders its own "no matches" + the bar to clear it. --%>
          <%= cond do %>
            <% not connected?(@socket) -> %>
              <.loading_state />
            <% @load_error? -> %>
              <.empty_state
                tone={:danger}
                icon="state.warning"
                title="Couldn't load runbooks"
              >
                Refresh the page to try again.
              </.empty_state>
            <% @runbooks == [] && @metadata.count == 0 &&
                 not LiveTable.has_active_filters?(@filter_params, @filters) -> %>
              <.empty_state icon="product.runbook" title="No runbooks yet">
                <%= if Runbooks.subject_can_author_runbooks?(@current_subject) do %>
                  Create a runbook from your runners' actions, ask your AI agent to create one, or
                  import a JSON definition.
                <% else %>
                  Published runbooks will appear here when available.
                <% end %>
              </.empty_state>
            <% true -> %>
              <%!-- Standalone live_table (self-framed cards panel) — matches runs/
                 runners. The console_shell already titles the page + holds the
                 "New runbook" action, so no list_section wrapper here (it would
                 double the heading and box the filter against a second border). --%>
              <LiveTable.live_table
                layout={:cards}
                id="runbooks"
                path={~p"/app/#{@current_account}/runbooks"}
                rows={@runbooks}
                metadata={@metadata}
                filter_params={@filter_params}
                filters={@filters}
                wrapper_class="divide-y divide-zinc-800/70"
              >
                <%!-- Canvas rows; the per-row icon disc died with the island. --%>
                <:item :let={runbook}>
                  <.list_row padding="py-4">
                    <%!-- Row 1: every role can inspect the structured definition;
                     the editor itself removes mutation controls for viewers. --%>
                    <:title>
                      <.link
                        navigate={~p"/app/#{@current_account}/runbooks/#{runbook.id}/edit"}
                        class="truncate font-medium text-zinc-100 hover:text-brand-300"
                      >
                        {runbook.title}
                      </.link>
                      <%!-- The live version rides the Run button that uses it, so
                       the title line carries no Live chip. A runbook with nothing
                       live is ALL unpublished — the amber signal is reserved for a
                       live release someone has already edited past. --%>
                      <.chip :if={is_nil(runbook.live_version)} tone={:neutral}>
                        Draft
                      </.chip>
                      <.tooltip
                        :if={runbook.live_version && runbook.draft_definition}
                        id={"runbook-#{runbook.id}-draft-tip"}
                        text="This runbook has unpublished workflow changes."
                        aria_label="Unpublished changes"
                        align={:left}
                        class="shrink-0"
                      >
                        <.status_dot tone={:amber} size={:md} />
                      </.tooltip>
                      <%!-- Headline risk — the most-severe step's risk, so the
                       operator sees how dangerous a runbook is before opening
                       it. Hidden when no step's action is in the catalog. --%>
                      <.risk_pill
                        :if={@runbook_risk[runbook.id]}
                        id={"runbook-#{runbook.id}-risk"}
                        risk={@runbook_risk[runbook.id]}
                      />
                    </:title>
                    <:meta>
                      <%!-- Row 2: description preview + slug --%>
                      <%!-- The slug is the runbook's machine handle — an operator
                           types it into MCP and the CLI, so a tail clipped off it
                           is unusable. The description is the elastic half: it
                           takes the slack and ellipsizes, the slug reads whole. --%>
                      <.meta_line>
                        <:seg :if={runbook.description && runbook.description != ""} truncate>
                          {preview(runbook.description)}
                        </:seg>
                        <:seg><span class="font-mono">{runbook.slug}</span></:seg>
                      </.meta_line>
                    </:meta>
                    <:actions>
                      <%!-- Navigation, but it shares this row with the bordered Run
                           button, and a row wears ONE button grammar (§7.47). --%>
                      <.button
                        navigate={
                          ~p"/app/#{@current_account}/audit?#{[target_kind: "runbook", target_id: runbook.id]}"
                        }
                        variant={:secondary}
                        size={:sm}
                      >
                        View audit trail
                      </.button>
                      <%!-- Secondary: the page's ONE brand fill is "New runbook" —
                       a green per row turns the fill into wallpaper. Only the
                       live release runs from this button; draft tests are a
                       separate AI-agent flow. --%>
                      <.button
                        :if={runbook.live_version && Runs.subject_can_dispatch_run?(@current_subject)}
                        navigate={~p"/app/#{@current_account}/runbooks/#{runbook.id}/run"}
                        variant={:secondary}
                        size={:sm}
                      >
                        Run v{runbook.live_version}
                      </.button>
                    </:actions>
                  </.list_row>
                </:item>
                <:empty>No runbooks match these filters.</:empty>
              </LiveTable.live_table>
          <% end %>
        </main>

        <aside id="runbooks-reading-rail" class="min-w-0 space-y-9">
          <section id="runbooks-docs-rail">
            <.section_header title="How runbooks work" />
            <p class="text-sm leading-6 text-zinc-400">
              Save workflow changes as a draft before publishing them. AI agents can also test
              drafts on your runners without publishing them.
            </p>
          </section>

          <%!-- Every execution across runbooks, newest first, paged on the
               rail's own URL keys and sized to the runbooks list beside it.
               "View action runs" can't stand in for paging: an execution held
               for approval as a whole has no action runs yet. --%>
          <section id="recent-runbook-runs">
            <.section_header title="Recent executions" actions_align={:baseline}>
              <:actions :if={@recent_executions != []}>
                <.link
                  navigate={~p"/app/#{@current_account}/runs?#{[source: "runbook"]}"}
                  class="group text-xs font-medium text-brand-400 hover:text-brand-300"
                >
                  View action runs <.cta_arrow class="ml-0.5 h-3.5 w-3.5" />
                </.link>
              </:actions>
            </.section_header>
            <%!-- A page emptied under its cursor is the pager's to explain;
                 "No executions yet." would deny the earlier pages. --%>
            <RunbookWorkflowComponents.recent_executions
              :if={
                not LiveTable.stale_page?(
                  length(@recent_executions),
                  @recent_executions_metadata,
                  @filter_params,
                  executions_prefix()
                )
              }
              executions={@recent_executions}
              load_error?={@recent_executions_error?}
              current_account={@current_account}
              show_runbook?
            />
            <LiveTable.paginator
              :if={not @recent_executions_error?}
              id="recent-runbook-runs"
              path={~p"/app/#{@current_account}/runbooks"}
              metadata={@recent_executions_metadata}
              filter_params={@filter_params}
              prefix={executions_prefix()}
              page_count={length(@recent_executions)}
              class="mt-3"
            />
          </section>
        </aside>
      </div>
    </.console_shell>
    """
  end

  defp preview(text) do
    if String.length(text) > 80, do: String.slice(text, 0, 80) <> "…", else: text
  end
end
