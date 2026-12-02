defmodule Emisar.RateLimiter do
  @moduledoc """
  A small fixed-window rate limiter backed by one public ETS table.

  No external dependency on purpose: for a security product every dependency
  is attack surface, and a handful of abuse-prevention counters don't warrant
  one. `check/3` is a single atomic `:ets.update_counter`; a periodic sweep
  drops expired windows so the table stays bounded.

  This is coarse abuse prevention (a fixed window can allow a brief burst
  across a window boundary), not a precise quota. Via `Emisar.Throttle` it backs
  the SSO discovery calls, the unauthenticated OAuth endpoints, the MCP surface,
  and the sign-in LiveViews that cannot sit behind a plug.

  The window is per node: the table is local, so a clustered deployment
  multiplies every configured limit by the node count. A cap that must hold
  exactly across the fleet belongs on a durable row instead — see
  `Emisar.Auth.SecurityAttemptWindow`, which is what the MFA and step-up caps
  use.
  """
  use GenServer

  @table __MODULE__
  @sweep_interval_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @type resolver :: (-> non_neg_integer() | :unlimited)
  @type limit :: pos_integer() | resolver() | {non_neg_integer(), resolver()}

  @doc """
  Records one hit for `key` and returns `:ok` while at most `limit` hits have
  occurred in the current `window_ms` window, otherwise `{:error, :rate_limited}`.

  The ETS object is `{{key, window_index}, count, expires_at_ms}`; the count is
  bumped atomically and `expires_at` is set once (on the window's first hit) so
  the sweep can reclaim it.

  `limit` may be a zero-arity function for a cap that costs a database read,
  such as one derived from a plan. It runs in the caller at most once per key
  per window on this node (two racing first hits may both run it, harmlessly),
  and its answer is stored beside the counter and swept with it. It may return
  `:unlimited`. Pass `{floor, resolver}` when the first `floor` hits are
  guaranteed. Only traffic above that floor needs the resolved cap.
  """
  @spec check(term(), limit(), pos_integer()) :: :ok | {:error, :rate_limited}
  def check(key, limit, window_ms) when is_integer(window_ms) do
    now = System.system_time(:millisecond)
    window = div(now, window_ms)
    entry = {key, window}
    expires_at = (window + 1) * window_ms
    count = :ets.update_counter(@table, entry, {2, 1}, {entry, 0, expires_at})
    check_window(count, limit, entry, expires_at)
  end

  defp check_window(count, {floor, _resolve}, _entry, _expires_at) when count <= floor, do: :ok

  defp check_window(count, {_floor, resolve}, entry, expires_at),
    do: within_limit(count, window_limit(resolve, entry, expires_at))

  defp check_window(count, limit, entry, expires_at),
    do: within_limit(count, window_limit(limit, entry, expires_at))

  defp window_limit(limit, _entry, _expires_at) when is_integer(limit), do: limit

  # Keyed `{:limit, {key, window}}`: a counter's window is always an integer,
  # so no counter entry can share this key.
  defp window_limit(resolve, entry, expires_at) do
    memo = {:limit, entry}

    case :ets.lookup(@table, memo) do
      [{^memo, limit, _expires_at}] ->
        limit

      [] ->
        limit = resolve.()
        :ets.insert(@table, {memo, limit, expires_at})
        limit
    end
  end

  defp within_limit(_count, :unlimited), do: :ok
  defp within_limit(count, limit) when count <= limit, do: :ok
  defp within_limit(_count, _limit), do: {:error, :rate_limited}

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.system_time(:millisecond)
    # Objects are {{key, window}, count, expires_at}; drop the expired ones.
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
