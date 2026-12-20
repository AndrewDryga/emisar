defmodule Emisar.Marketing.Conversions do
  @moduledoc """
  Best-effort advertising conversions, separate from product analytics.
  Only a provider's own click ID, the event type, time and an opaque
  deduplication ID leave Portal. No account or browser details are forwarded.
  """

  alias Emisar.{Accounts, Config, Crypto, RateLimiter}
  alias Emisar.Marketing.XClient
  require Logger

  @doc false
  def public_page_events(path, events, attribution) do
    events
    |> Enum.map(&milestone(path, &1))
    |> Enum.uniq()
    |> Enum.each(fn
      nil -> :ok
      stage -> report(stage, attribution)
    end)
  end

  defp milestone("/", {"page_visible", _}), do: :home
  defp milestone("/", {"page_engaged", %{"seconds" => 10}}), do: :engaged
  defp milestone("/sign_up", {"page_visible", _}), do: :registration
  defp milestone(_path, _event), do: nil

  @doc false
  def signup_code_requested(attribution), do: report(:lead, attribution)

  @doc false
  def account_signed_up(%Accounts.Membership{id: id}, attribution) do
    report(:signup, attribution, id)
  end

  defp report(stage, attribution, membership_id \\ nil)

  defp report(stage, %{x_click_id: click}, membership_id)
       when is_binary(click) and byte_size(click) in 1..255 do
    config = Config.get_env(:emisar, :x_ads_conversions)

    case get_in(config, [:event_ids, stage]) do
      nil ->
        observe(stage, :unconfigured)

      event_id ->
        id = conversion_id(stage, click, membership_id)

        # Suppress repeated beacons locally. The same ID on every node and
        # retry also lets X deduplicate across requests and rolling restarts.
        case RateLimiter.check({:x_conversion, id}, 1, :timer.minutes(30)) do
          :ok ->
            dispatch(stage, config, %{
              event_id: event_id,
              conversion_id: id,
              conversion_time: DateTime.utc_now(:millisecond) |> DateTime.to_iso8601(),
              x_click_id: click
            })

          {:error, :rate_limited} ->
            observe(stage, :duplicate)
        end
    end
  end

  defp report(stage, _attribution, _membership_id), do: observe(stage, :ineligible)

  defp conversion_id(:signup, _click, id),
    do: Crypto.hash_hex("marketing-conversion:account-signed-up:" <> id)

  defp conversion_id(stage, click, _id),
    do: Crypto.hash_hex("marketing-conversion:#{stage}:" <> click)

  defp dispatch(stage, config, event) do
    supervisor = Application.fetch_env!(:emisar, :task_supervisor)
    sender = Config.get_env(:emisar, :x_ads_conversion_sender, &XClient.send_conversion/2)

    case Task.Supervisor.start_child(supervisor, fn ->
           deliver(stage, fn -> sender.(config, event) end, [250, 1_000])
         end) do
      {:ok, _pid} -> :ok
      {:error, _reason} -> failed(stage, :dispatch)
    end
  end

  defp deliver(stage, send_event, delays) do
    observe(stage, :attempted)

    case send_event.() do
      :ok ->
        observe(stage, :processed)

      {:error, reason} ->
        if delays != [] and transient?(reason) do
          [delay | remaining] = delays
          observe(stage, :retry)
          Process.sleep(delay)
          deliver(stage, send_event, remaining)
        else
          failed(stage, reason)
        end
    end
  end

  defp transient?({:http, status}), do: status in [408, 429] or status in 500..599
  defp transient?({:transport, _reason}), do: true
  defp transient?(_reason), do: false

  defp failed(stage, reason) do
    error =
      case reason do
        {:http, status} when is_integer(status) -> "http_#{status}"
        :unprocessed -> "unprocessed"
        :dispatch -> "dispatch"
        _ -> "request"
      end

    Logger.warning("x_ads_conversion.failed", stage: stage, error: error)
    observe(stage, :failed)
  end

  defp observe(stage, outcome) do
    :telemetry.execute([:emisar, :marketing, :x_conversion], %{count: 1}, %{
      stage: stage,
      outcome: outcome
    })
  end
end
