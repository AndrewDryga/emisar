defmodule EmisarWeb.MetricsPlugTest do
  use ExUnit.Case, async: false
  alias EmisarWeb.{MetricsPlug, Telemetry}

  setup do
    Enum.each(Telemetry.reporters(), &start_supervised!/1)
  end

  test "GET /metrics returns the reporter's Prometheus scrape" do
    :telemetry.execute(
      [:emisar, :portal, :browser, :transport_fallback],
      %{count: 1, elapsed_ms: 12},
      %{view: "Example", reason: :timeout}
    )

    conn =
      :get
      |> Plug.Test.conn("/metrics")
      |> MetricsPlug.call(MetricsPlug.init([]))

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
    assert conn.resp_body =~ "# TYPE emisar_portal_browser_transport_fallback_count counter"

    assert conn.resp_body =~
             ~s(emisar_portal_browser_transport_fallback_count{reason="timeout",view="Example"} 1\n)

    assert conn.resp_body =~
             ~s(emisar_portal_browser_transport_fallback_elapsed_ms_count{reason="timeout",view="Example"} 1\n)
  end

  test "repeated observations take bounded space without a scraper and keep cumulative totals" do
    event = [:phoenix, :router_dispatch, :stop]
    tags = %{route: "/readyz"}
    duration = System.convert_time_unit(5, :millisecond, :native)

    for _ <- 1..10_000, do: :telemetry.execute(event, %{duration: duration}, tags)

    assert :ets.info(:prometheus_metrics_dist, :size) == 0
    assert :ets.info(Telemetry.Histograms, :size) == 1
    body = scrape()

    assert body =~
             ~s(phoenix_router_dispatch_stop_duration_bucket{route="/readyz",le="5"} 10000\n)

    assert body =~ ~s(phoenix_router_dispatch_stop_duration_count{route="/readyz"} 10000\n)
    assert body =~ ~s(phoenix_router_dispatch_stop_duration_sum{route="/readyz"} #{50_000.0}\n)

    :telemetry.execute(event, %{duration: duration * 3000}, tags)
    :telemetry.execute(event, %{duration: div(duration, 2)}, %{route: "/healthz"})

    body = scrape()

    assert body =~
             ~s(phoenix_router_dispatch_stop_duration_bucket{route="/readyz",le="10000"} 10000\n)

    assert body =~
             ~s(phoenix_router_dispatch_stop_duration_bucket{route="/readyz",le="+Inf"} 10001\n)

    assert body =~ ~s(phoenix_router_dispatch_stop_duration_sum{route="/healthz"} 2.5\n)
    assert body =~ ~s(phoenix_router_dispatch_stop_duration_count{route="/healthz"} 1\n)
  end

  test "concurrent writers and scrapes preserve byte totals and cumulative buckets" do
    tasks =
      for bytes <- [10_000, 25_000, 30_000, 50_000] do
        Task.async(fn ->
          for _ <- 1..1_000 do
            :telemetry.execute(
              [:emisar, :portal, :browser, :navigation],
              %{dom_bytes: bytes},
              %{view: "Example", transport: :websocket}
            )
          end

          scrape()
        end)
      end

    Task.await_many(tasks)
    body = scrape()
    metric = "emisar_portal_browser_navigation_dom_bytes"
    labels = ~s(transport="websocket",view="Example")
    assert body =~ ~s(#{metric}_bucket{#{labels},le="25000"} 2000\n)
    assert body =~ ~s(#{metric}_bucket{#{labels},le="50000"} 4000\n)
    assert body =~ ~s(#{metric}_count{#{labels}} 4000\n)
    assert body =~ ~s(#{metric}_sum{#{labels}} 115000000\n)
  end

  test "client-supplied channel events cannot create new time series" do
    for event <- ["chunk" | Enum.map(1..100, &"unknown-#{&1}")] do
      :telemetry.execute([:phoenix, :channel_handled_in], %{duration: 1}, %{event: event})
    end

    body = scrape()
    assert body =~ ~s(phoenix_channel_handled_in_duration_count{event="chunk"} 1\n)
    assert body =~ ~s(phoenix_channel_handled_in_duration_count{event="other"} 100\n)
    refute body =~ "unknown-"
  end

  test "all other requests are refused" do
    for {method, path} <- [{:get, "/"}, {:post, "/metrics"}] do
      conn =
        method
        |> Plug.Test.conn(path)
        |> MetricsPlug.call(MetricsPlug.init([]))

      assert conn.status == 404
      assert conn.resp_body == "Not Found"
    end
  end

  defp scrape do
    conn = Plug.Test.conn(:get, "/metrics")
    MetricsPlug.call(conn, MetricsPlug.init([])).resp_body
  end
end
