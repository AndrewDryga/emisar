defmodule Emisar.ApiKeys.Jobs.ExpiryNotices do
  @moduledoc """
  Warns before an MCP connection's access ends. Rotation never moves a key's
  expiry, so a week before it the key's accountable person gets one email
  naming the connection, the date, and where to create its replacement: the
  member the key acts as, or — for a service account, which has no inbox — the
  person who issued the key. The MCP `initialize` instructions carry the same
  warning to the connected agent.

  Idempotency (IL-13): the work set is derived each tick from
  `api_keys.expiry_notice_sent_at`, and the warning is CLAIMED — stamped under
  a row lock while still unset — before the mailer is called, so a repeated or
  concurrent tick cannot send it twice. A rotation successor inherits the
  stamp. A key with no reachable recipient stays unstamped and is reconsidered
  next tick; a delivery failure after a won claim is logged, not retried.
  """
  use Emisar.Jobs.Job,
    otp_app: :emisar,
    every: :timer.hours(1),
    initial_delay: :timer.minutes(7)

  alias Emisar.{Accounts, ApiKeys, Jobs, Mailers}
  alias Emisar.ApiKeys.ApiKey
  require Logger

  @keys_per_page 100

  @impl Emisar.Jobs.Executors.GloballyUnique
  def execute(config) do
    now = DateTime.utc_now()
    limit = Keyword.get(config, :limit, @keys_per_page)

    Jobs.Sweep.each_row(
      limit,
      &ApiKeys.list_keys_due_for_expiry_notice(now, limit: &1, after_key_id: &2),
      &notify/1
    )
  end

  defp notify(%ApiKey{} = key) do
    owner = Accounts.peek_active_membership(key.account_id, key.created_by_membership_id)

    with %Accounts.Membership{email: email} = recipient when is_binary(email) <-
           recipient(key, owner),
         {:ok, _claimed} <- ApiKeys.mark_expiry_notice_sent(key) do
      deliver(recipient, key, service_account(owner))
    else
      _ -> :ok
    end
  end

  defp recipient(%ApiKey{} = key, %Accounts.Membership{kind: :service_account}), do: issuer(key)
  defp recipient(%ApiKey{}, owner), do: owner

  defp issuer(%ApiKey{issued_by_membership_id: nil}), do: nil

  defp issuer(%ApiKey{} = key),
    do: Accounts.peek_active_membership(key.account_id, key.issued_by_membership_id)

  # A service account's key is replaced from that service account, so the
  # email names it and links there instead of to a personal key.
  defp service_account(%Accounts.Membership{kind: :service_account} = owner), do: owner
  defp service_account(_owner), do: nil

  defp deliver(recipient, %ApiKey{} = key, service_account) do
    case Mailers.UserNotifier.deliver_api_key_expiry_notice(
           recipient,
           key,
           key.account,
           service_account
         ) do
      {:ok, %{suppressed: true}} ->
        :ok

      {:ok, _} ->
        Logger.info("api_key_expiry_notice.sent", account_id: key.account_id)

      {:error, reason} ->
        Logger.warning("api_key_expiry_notice.failed",
          account_id: key.account_id,
          error: Mailers.UserNotifier.failure_label(reason)
        )
    end
  end
end
