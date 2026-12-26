defmodule EmisarWeb.Telemetry.Histograms do
  @moduledoc false
  use GenServer
  alias TelemetryMetricsPrometheus.Core.{EventHandler, Exporter, Registry}

  def start_link(metrics), do: GenServer.start_link(__MODULE__, metrics, name: __MODULE__)

  def scrape, do: GenServer.call(__MODULE__, :scrape)

  @impl true
  def init(metrics) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :public, :set, write_concurrency: true])
    table = :ets.whereis(__MODULE__)

    for metric <- metrics do
      bounds = Registry.validate_distribution_buckets!(metric)
      # One key, an integer sum, one counter per finite bound and one overflow counter.
      empty = Tuple.duplicate(0, length(bounds) + 3)
      id = {__MODULE__, metric.name}
      # An untrappable exit leaves the global telemetry handler behind.
      :telemetry.detach(id)

      config = {table, metric, bounds, empty, scale(metric.unit)}
      :ok = :telemetry.attach(id, metric.event_name, &__MODULE__.observe/4, config)
    end

    {:ok, metrics}
  end

  @impl true
  def terminate(_reason, metrics) do
    for metric <- metrics, do: :telemetry.detach({__MODULE__, metric.name})
    :ok
  end

  # Run in the emitter. A single ETS operation commits both fields so a
  # concurrent scrape always sees a matching sum and bucket count.
  def observe(_event, measurements, metadata, {table, metric, bounds, empty, scale}) do
    with true <- EventHandler.keep?(metric.keep, metadata),
         {:ok, value} <- EventHandler.get_measurement(measurements, metadata, metric.measurement),
         tags = metric.tag_values.(metadata),
         :ok <- EventHandler.validate_tags_in_tag_values(metric.tags, tags) do
      key = {metric.name, Map.take(tags, metric.tags)}
      bucket = Enum.find_index(bounds, &(value <= &1)) || length(bounds)
      increment = round(value * scale)
      update(table, key, [{2, increment}, {3 + bucket, 1}], empty)
    end

    :ok
  end

  defp update(table, key, increments, empty) do
    :ets.update_counter(table, key, increments, empty)
  rescue
    # An in-flight observation may outlive its table. Raising here would make
    # telemetry detach the replacement handler with the same ID.
    error in ArgumentError ->
      if :ets.info(table) != :undefined, do: reraise(error, __STACKTRACE__)
  end

  # ETS counters are integers. Preserve native timings down to nanoseconds
  # while keeping byte counts in their original units.
  defp scale(:millisecond), do: 1_000_000
  defp scale(:byte), do: 1

  @impl true
  def handle_call(:scrape, _from, metrics) do
    rows =
      __MODULE__
      |> :ets.tab2list()
      |> Enum.map(&Tuple.to_list/1)
      |> Enum.group_by(fn [{name, _labels} | _] -> name end)

    series =
      for metric <- metrics, samples = rows[metric.name], into: %{} do
        {metric.name, Enum.map(samples, &histogram(&1, metric))}
      end

    {:reply, Exporter.export(series, metrics), metrics}
  end

  defp histogram([key, sum | counts], metric) do
    cumulative = Enum.scan(counts, &+/2)
    buckets = Enum.zip(metric.reporter_options[:buckets] ++ ["+Inf"], cumulative)
    total = if metric.unit == :byte, do: sum, else: sum / scale(metric.unit)
    {key, {buckets, List.last(cumulative), total}}
  end
end
