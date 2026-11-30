defmodule Emisar.Repo.Migrations.MakeApiKeyExpiryFinal do
  use Ecto.Migration

  # An MCP key's expiry is now when its connection's access ends: rotation keeps
  # it, and a key minted without one gets a year instead of 30 days. Until now
  # every rotation successor took a fresh 30-day default, so a live key whose
  # connection began with that default would end at the next 30-day mark. Those
  # connections move to their original key's creation plus a year, the date the
  # same blank form would give them today. A connection whose original key had
  # an operator-chosen date keeps its rows as they are: that choice is not
  # extended. The default is recognised by its span — computed just before the
  # row's `inserted_at`, it ends within seconds short of 30 days after it — and by
  # its microseconds: the form stores a chosen date as 23:59:59 or a chosen minute
  # as HH:MM:00, both with none. The original key is the lineage row without
  # `replaces_id`. Ring eviction can hard-delete a never-used quick key that was
  # manually rotated, which clears its successor's back-link, so a row whose own
  # creation was audited as a replacement is never taken for an original.
  def up do
    alter table(:api_keys) do
      add :expiry_notice_sent_at, :utc_datetime_usec
    end

    flush()

    execute("""
    UPDATE api_keys AS k
    SET expires_at = origin.inserted_at + interval '365 days',
        updated_at = now() AT TIME ZONE 'UTC'
    FROM api_keys AS origin
    WHERE origin.account_id = k.account_id
      AND origin.credential_lineage_id = k.credential_lineage_id
      AND origin.replaces_id IS NULL
      AND origin.kind = 'mcp'
      AND origin.expires_at IS NOT NULL
      AND extract(epoch FROM origin.inserted_at + interval '30 days' - origin.expires_at)
          BETWEEN 0 AND 5
      AND extract(microseconds FROM origin.expires_at)::bigint % 1000000 <> 0
      AND NOT EXISTS (
        SELECT 1 FROM audit_events AS e
        WHERE e.account_id = origin.account_id
          AND e.event_type = 'api_key.created'
          AND e.target_id = origin.id
          AND e.payload->>'replaces_id' IS NOT NULL
      )
      AND k.kind = 'mcp'
      AND k.revoked_at IS NULL
      AND k.deleted_at IS NULL
      AND k.expires_at > now() AT TIME ZONE 'UTC'
    """)
  end

  # The moved expiries stay: the old dates cannot be told apart once moved.
  def down do
    alter table(:api_keys) do
      remove :expiry_notice_sent_at
    end
  end
end
