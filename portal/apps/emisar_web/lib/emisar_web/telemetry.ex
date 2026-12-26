defmodule EmisarWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics
  alias EmisarWeb.Telemetry.Histograms
  alias TelemetryMetricsPrometheus.Core

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    # Keep the listener behind its reporter. If the reporter dies, rest_for_one
    # replaces both so the still-listening endpoint cannot scrape stale state.
    children = reporter_children() ++ poller_children()

    Supervisor.init(children, strategy: :rest_for_one)
  end

  # Telemetry poller — runs `periodic_measurements/0` every 10s to refresh the
  # approval-queue, runner-connection and published-catalog gauges. VM gauges
  # (memory, run queue lengths) come from telemetry_poller's own default
  # poller, which the library starts separately. Disabled in tests
  # because the samplers do fleet-wide DB reads outside an ExUnit sandbox owner;
  # the sampler functions themselves are still covered directly.
  defp poller_children do
    if Application.get_env(:emisar_web, :enable_telemetry_poller, true) do
      [{:telemetry_poller, measurements: periodic_measurements(), period: 10_000}]
    else
      []
    end
  end

  # Prometheus exporter on a sibling port from the main endpoint so a
  # private scrape (VPC collector, kubelet, vmagent) can hit
  # `/metrics` without being routable from the public internet. The
  # port is separate from the application listener; tweak via `METRICS_PORT`.
  #
  # Disabled in :test (the in-process port collision breaks the suite).
  # In :dev the metrics are still useful for local Grafana — set the
  # env var or leave the 9091 default.
  defp reporter_children do
    # Defaults to on; `config/test.exs` flips it off because the in-process
    # listener collides with anything else trying to use 9091. `Mix.env/0`
    # isn't available in a release, so the default value can't reference it.
    if Application.get_env(:emisar_web, :enable_prometheus_exporter, true) do
      # Blank counts as absent, the rule config/runtime.exs states for every
      # optional variable — `METRICS_PORT=` would otherwise raise at boot.
      port =
        case System.get_env("METRICS_PORT") do
          port when port in [nil, ""] -> 9091
          port -> String.to_integer(port)
        end

      reporters() ++ [{Bandit, plug: EmisarWeb.MetricsPlug, port: port}]
    else
      []
    end
  end

  # Core buffers each distribution sample until a scrape. A collector is
  # optional, so record histograms in fixed buckets at observation time.
  def reporters do
    {histograms, scalars} =
      Enum.split_with(metrics(), &is_struct(&1, Telemetry.Metrics.Distribution))

    [{Core, metrics: scalars, start_async: false}, {Histograms, histograms}]
  end

  def scrape, do: [Core.scrape(), Histograms.scrape()]

  @latency_buckets [5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10_000]
  @db_buckets [1, 5, 10, 25, 50, 100, 250, 500, 1000, 5000]
  @dom_byte_buckets [25_000, 50_000, 100_000, 200_000, 400_000, 800_000, 1_600_000]

  def metrics do
    [
      # Phoenix Metrics
      distribution("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("phoenix.socket_connected.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      sum("phoenix.socket_drain.count"),
      distribution("phoenix.channel_joined.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("phoenix.channel_handled_in.duration",
        tags: [:event],
        tag_values: &channel_tags/1,
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),

      # LiveView metrics — the operator UI is almost entirely LV, so
      # mount/event/params latency IS the perceived app latency. Tagged
      # by view module (bounded cardinality: one label per LV).
      distribution("phoenix.live_view.mount.stop.duration",
        tags: [:view],
        tag_values: &live_view_tags/1,
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("phoenix.live_view.handle_params.stop.duration",
        tags: [:view],
        tag_values: &live_view_tags/1,
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("phoenix.live_view.handle_event.stop.duration",
        # LiveView event names come from the client frame. Exporting them as a
        # Prometheus label lets a hostile client manufacture unbounded series,
        # so retain only the server-owned view module tag.
        tags: [:view],
        tag_values: &live_view_tags/1,
        unit: {:native, :millisecond},
        reporter_options: [buckets: @latency_buckets]
      ),

      # Browser hints complement the authoritative server spans above: the
      # whole navigation as perceived by the tab, its resulting DOM weight,
      # and why Phoenix abandoned WebSocket. All tags are normalized in
      # PortalPerformance; the client cannot manufacture label cardinality.
      distribution("emisar.portal.browser.navigation.duration_ms",
        tags: [:view, :transport],
        unit: :millisecond,
        reporter_options: [buckets: @latency_buckets]
      ),
      distribution("emisar.portal.browser.navigation.dom_bytes",
        tags: [:view, :transport],
        unit: :byte,
        reporter_options: [buckets: @dom_byte_buckets]
      ),
      counter("emisar.portal.browser.transport_fallback.count", tags: [:view, :reason]),
      distribution("emisar.portal.browser.transport_fallback.elapsed_ms",
        tags: [:view, :reason],
        unit: :millisecond,
        reporter_options: [buckets: @latency_buckets]
      ),

      # Database Metrics — only the wait + query times are actionable for
      # ops dashboards; total/decode/idle are derivable or noisy.
      distribution("emisar.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "Time spent executing the query",
        reporter_options: [buckets: @db_buckets]
      ),
      distribution("emisar.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "Time spent waiting for a database connection",
        reporter_options: [buckets: @db_buckets]
      ),

      # Recurrent job metrics — surface slow/failing background sweeps.
      distribution("emisar.job.finished.duration",
        unit: {:native, :millisecond},
        tags: [:job],
        reporter_options: [buckets: @latency_buckets]
      ),
      counter("emisar.job.failed.count", tags: [:job, :kind]),
      counter("emisar.marketing.x_conversion.count", tags: [:stage, :outcome]),
      distribution("emisar.job.failed.duration",
        unit: {:native, :millisecond},
        tags: [:job, :kind],
        reporter_options: [buckets: @latency_buckets]
      ),

      # Domain — run outcomes. A counter by terminal status (bounded enum) so
      # operators can chart the success / failure / denied / timeout mix, plus
      # a duration distribution. Fleet-wide; never tagged by account (series
      # cardinality + tenant enumeration — see Emisar.Telemetry).
      counter("emisar.run.finished.count", tags: [:status]),
      distribution("emisar.run.finished.duration_ms",
        tags: [:status],
        unit: :millisecond,
        description: "Wall-clock duration of a finished run, by terminal status",
        reporter_options: [buckets: @latency_buckets]
      ),
      counter("emisar.billing.webhook.count",
        tags: [:outcome],
        description: "Paddle webhook events processed, by outcome (applied / duplicate / failed)"
      ),
      counter("emisar.approval.decided.count",
        tags: [:decision],
        description:
          "Approval requests resolved, by terminal decision (approved / denied / expired)"
      ),
      # Approval queue gauges (sampled by Emisar.Telemetry.measure_approval_queue/0)
      # — the SLO signal "are approvals waiting too long?". Fleet-wide, untagged.
      last_value("emisar.approvals.pending.count",
        description: "Unresolved approval requests across the fleet (gauge)"
      ),
      last_value("emisar.approvals.pending.oldest_age_seconds",
        description: "Age of the longest-waiting unresolved approval request, in seconds (gauge)"
      ),
      # Runbook recovery gauges are emitted by the five-second durable sweep.
      last_value("emisar.runbooks.recovery.active",
        description: "Active runbook executions across the fleet (gauge)"
      ),
      last_value("emisar.runbooks.recovery.waiting",
        description: "Runbook items waiting for another observation (gauge)"
      ),
      last_value("emisar.runbooks.recovery.overdue",
        description: "Runbook waits past their next observation time (gauge)"
      ),
      last_value("emisar.runbooks.recovery.recovery_lag_seconds",
        description: "Age of the oldest overdue runbook wait, in seconds (gauge)"
      ),
      last_value("emisar.runbooks.recovery.callback_batch",
        description: "Lost run callbacks reconciled by the latest recovery cycle (gauge)"
      ),
      last_value("emisar.runbooks.recovery.execution_batch",
        description: "Executions advanced by the latest recovery cycle (gauge)"
      ),
      last_value("emisar.runbooks.recovery.scrub_batch",
        description: "Terminal raw payloads scrubbed by the latest recovery cycle (gauge)"
      ),
      last_value("emisar.runbooks.recovery.saturated_batches",
        description: "Recovery work classes that filled their bounded batch (gauge)"
      ),
      # Runner connection tally (sampled by Emisar.Telemetry.measure_runner_connections/0)
      # from the DURABLE connection record — fleet-wide capacity + offline trend.
      # Presence is the live per-account truth; this trails an ungraceful drop.
      last_value("emisar.runners.connection.connected",
        description: "Runners whose last connection-record event was a connect (gauge)"
      ),
      last_value("emisar.runners.connection.disconnected",
        description: "Runners whose last connection-record event was a disconnect (gauge)"
      ),
      last_value("emisar.runners.connection.never_connected",
        description: "Registered runners that have never connected (gauge)"
      ),
      last_value("emisar.runners.connection.disabled",
        description: "Disabled runners (gauge)"
      ),
      # Published pack catalog freshness (sampled by
      # Emisar.Telemetry.measure_published_catalog/0). A catalog the portal
      # cannot refresh fails SILENTLY — it keeps serving the last-good document,
      # so auto-trust freezes at that snapshot and new pack versions stop
      # reaching the fleet, with only a log line. Alert on a rising age.
      last_value("emisar.catalog.published.age_seconds",
        description:
          "Seconds since the published catalog last validated; a rising value means " <>
            "auto-trust is frozen on the last-good document (gauge)"
      ),
      # One event carries how many descriptors a runner state rejected, so this
      # sums the measurement rather than counting events.
      sum("emisar.catalog.descriptor_rejected.count",
        description:
          "Runner-advertised action descriptors the catalog refused, so the action is " <>
            "absent from that runner's list"
      ),
      last_value("emisar.catalog.published.packs",
        description: "Packs in the catalog currently served (gauge)"
      ),
      # VM Metrics — last_value, not distribution: these are gauges
      # sampled periodically, not per-event histograms. system_counts
      # come free with telemetry_poller's default measurements; the
      # atom count is the early-warning line for atom-table leaks
      # (IL-14's failure mode made visible).
      last_value("vm.memory.total", unit: {:byte, :kilobyte}),
      last_value("vm.total_run_queue_lengths.total"),
      last_value("vm.total_run_queue_lengths.cpu"),
      last_value("vm.total_run_queue_lengths.io"),
      last_value("vm.system_counts.process_count"),
      last_value("vm.system_counts.atom_count"),
      last_value("vm.system_counts.port_count")
    ]
  end

  # Phoenix.LiveView telemetry metadata carries the socket; reduce it to
  # the view module name so Prometheus labels stay bounded and readable.
  defp live_view_tags(%{socket: socket}), do: %{view: inspect(socket.view)}
  defp live_view_tags(_metadata), do: %{view: "unknown"}

  # Phoenix channel event names come from the wire. Keep the upload channel's
  # event and group unrecognized names into a single series.
  defp channel_tags(%{event: "chunk"}), do: %{event: "chunk"}
  defp channel_tags(_metadata), do: %{event: "other"}

  defp periodic_measurements do
    [
      # Fleet-wide domain gauges — each reads an aggregate and emits; the
      # matching `last_value` metric is defined above. Fleet-wide / no account_id.
      {Emisar.Telemetry, :measure_approval_queue, []},
      {Emisar.Telemetry, :measure_runner_connections, []},
      {Emisar.Telemetry, :measure_published_catalog, []}
    ]
  end
end
