defmodule Emisar.ApiKeys.ApiKey.Query do
  use Emisar, :query
  alias Emisar.Repo.{Filter, Like}

  def all,
    do: from(api_keys in Emisar.ApiKeys.ApiKey, as: :api_keys)

  def none(queryable), do: where(queryable, false)

  def not_deleted(queryable \\ all()),
    do: where(queryable, [api_keys: k], is_nil(k.deleted_at))

  def by_id(queryable, id),
    do: where(queryable, [api_keys: k], k.id == ^id)

  def by_ids(queryable \\ all(), ids) when is_list(ids),
    do: where(queryable, [api_keys: k], k.id in ^ids)

  @doc "Selects only the key ids — for the OAuth cleanup's stale-backing-key lookup."
  def select_ids(queryable),
    do: select(queryable, [api_keys: k], k.id)

  @doc "Selects the key's issuer membership id — see `ApiKey`'s `issued_by_membership`."
  def select_issuer_id(queryable),
    do: select(queryable, [api_keys: k], k.issued_by_membership_id)

  @doc "Selects `{key_id, last_used_at}` for the Agents page's bounded activity poll."
  def select_usage_timestamps(queryable),
    do: select(queryable, [api_keys: k], {k.id, k.last_used_at})

  def by_account_id(queryable, account_id),
    do: where(queryable, [api_keys: k], k.account_id == ^account_id)

  def by_created_by_membership_id(queryable, membership_id),
    do: where(queryable, [api_keys: k], k.created_by_membership_id == ^membership_id)

  def by_created_by_membership_ids(queryable, membership_ids),
    do: where(queryable, [api_keys: k], k.created_by_membership_id in ^membership_ids)

  @doc "One expiry summary per minting membership, without loading its keys."
  def select_member_key_expirations(queryable) do
    queryable
    |> group_by([api_keys: k], k.created_by_membership_id)
    |> select(
      [api_keys: k],
      {k.created_by_membership_id,
       %{latest_expiry: max(k.expires_at), non_expiring?: count(k.expires_at) < count(k.id)}}
    )
  end

  def by_credential_lineage_id(queryable \\ all(), lineage_id),
    do: where(queryable, [api_keys: k], k.credential_lineage_id == ^lineage_id)

  def rotation_children(queryable, replaced_ids, rotated_to_ids)
      when is_list(replaced_ids) and is_list(rotated_to_ids) do
    where(
      queryable,
      [api_keys: k],
      k.replaces_id in ^replaced_ids or k.id in ^rotated_to_ids
    )
  end

  def not_revoked(queryable \\ all()),
    do: where(queryable, [api_keys: k], is_nil(k.revoked_at))

  def not_expired(queryable \\ all(), %DateTime{} = now),
    do: where(queryable, [api_keys: k], is_nil(k.expires_at) or k.expires_at > ^now)

  @doc "Keys an agent can still authenticate with at `now` — `ApiKeys.key_usable?/2` in SQL."
  def usable(queryable \\ not_deleted(), %DateTime{} = now) do
    queryable
    |> not_revoked()
    |> not_expired(now)
    |> where([api_keys: k], not is_nil(k.created_by_membership_id))
  end

  @doc "One aggregate row: usable count, how many ever called, called since `since`, last call."
  def select_agent_posture(queryable, %DateTime{} = since) do
    select(queryable, [api_keys: k], %{
      live: count(k.id),
      connected: filter(count(k.id), not is_nil(k.last_used_at)),
      active_today: filter(count(k.id), k.last_used_at >= ^since),
      last_call_at: max(k.last_used_at)
    })
  end

  def expiring(queryable \\ all()),
    do: where(queryable, [api_keys: k], not is_nil(k.expires_at))

  @doc "Keys whose expiry falls at or before `until`."
  def expiring_by(queryable, %DateTime{} = until),
    do: where(queryable, [api_keys: k], k.expires_at <= ^until)

  @doc """
  Keys whose connection has not been warned about this expiry on any of its
  rows. A successor inherits the stamp, but a warned successor revoked before
  its first use leaves the predecessor unstamped, and it must not warn again.
  """
  def expiry_notice_unsent(queryable) do
    warned =
      from(w in Emisar.ApiKeys.ApiKey,
        where:
          w.account_id == parent_as(:api_keys).account_id and
            w.credential_lineage_id == parent_as(:api_keys).credential_lineage_id and
            w.expires_at == parent_as(:api_keys).expires_at and
            not is_nil(w.expiry_notice_sent_at),
        select: 1
      )

    where(queryable, [api_keys: k], not exists(subquery(warned)))
  end

  @doc """
  The row each connection still authenticates with: no successor, or one that
  can no longer authenticate at `now` (revoked or deleted before its first use).
  """
  def without_usable_successor(queryable, %DateTime{} = now) do
    usable_successor =
      from(s in Emisar.ApiKeys.ApiKey,
        where:
          s.id == parent_as(:api_keys).rotated_to_id and is_nil(s.revoked_at) and
            is_nil(s.deleted_at) and (is_nil(s.expires_at) or s.expires_at > ^now),
        select: 1
      )

    where(
      queryable,
      [api_keys: k],
      is_nil(k.rotated_to_id) or not exists(subquery(usable_successor))
    )
  end

  @doc "Keys whose account is neither deleted nor disabled, with that account preloaded."
  def with_active_account(queryable) do
    queryable
    |> join(:inner, [api_keys: k], a in assoc(k, :account), as: :account)
    |> where([account: a], is_nil(a.deleted_at) and is_nil(a.disabled_at))
    |> preload([account: a], account: a)
  end

  def ordered_by_id(queryable), do: order_by(queryable, [api_keys: k], asc: k.id)

  def after_id(queryable, id), do: where(queryable, [api_keys: k], k.id > ^id)

  def limit_to(queryable, limit), do: limit(queryable, ^limit)

  def by_rotation_support(queryable, supported),
    do: where(queryable, [api_keys: k], k.auto_rotation_supported == ^supported)

  def lock_for_update(queryable), do: lock(queryable, "FOR UPDATE")

  @doc """
  Hides auto-generated keys until an LLM has authenticated with one.
  Auto-unused entries stay invisible to operator-facing surfaces.
  """
  def visible_to_operators(queryable \\ not_deleted()) do
    where(queryable, [api_keys: k], is_nil(k.auto_generated_at) or not is_nil(k.last_used_at))
  end

  def ordered_by_recent(queryable \\ not_deleted()),
    do: order_by(queryable, [api_keys: k], desc: k.inserted_at)

  def by_key_prefix(queryable \\ all(), prefix),
    do: where(queryable, [api_keys: k], k.key_prefix == ^prefix)

  @doc """
  Restricts to keys of a given `kind` (`:mcp` LLM-bridge keys vs
  `:audit_export` SIEM tokens) — the type split behind the agents-page
  and audit-page lists.
  """
  def by_kind(queryable \\ all(), kind) when is_atom(kind),
    do: where(queryable, [api_keys: k], k.kind == ^kind)

  @doc """
  OAuth backing keys — non-expiring MCP keys. Consent mints these with no expiry
  (`ApiKeys.create_backing_key/3`) because OAuth owns their lifecycle, while every
  operator-minted MCP key carries one — so `:mcp` + no `expires_at` uniquely marks
  an OAuth-backed connection.
  """
  def oauth_backing(queryable \\ all()),
    do: where(queryable, [api_keys: k], k.kind == :mcp and is_nil(k.expires_at))

  def never_used(queryable \\ all()),
    do: where(queryable, [api_keys: k], is_nil(k.last_used_at))

  def inserted_before(queryable \\ all(), cutoff),
    do: where(queryable, [api_keys: k], k.inserted_at < ^cutoff)

  @doc """
  Auto-generated keys that no LLM has ever authenticated with — the
  pool that ring eviction draws from.
  """
  def auto_unused(queryable \\ not_deleted()) do
    where(queryable, [api_keys: k], not is_nil(k.auto_generated_at) and is_nil(k.last_used_at))
  end

  @doc """
  Rows to drop when the per-account ring of auto-unused keys overflows
  `cap`: any auto-unused key that is BOTH beyond the `cap` newest AND
  was minted before `protected_floor` (anything within the grace
  window is preserved so a freshly-pasted snippet never disappears
  before the LLM gets a chance to bind).
  """
  def evictable_quick_overflow(account_id, cap, protected_floor) do
    overflow_ids =
      auto_unused()
      |> by_account_id(account_id)
      |> order_by([api_keys: k], desc: k.auto_generated_at)
      |> offset(^cap)
      |> select([api_keys: k], k.id)

    all()
    |> by_account_id(account_id)
    |> where(
      [api_keys: k],
      k.id in subquery(overflow_ids) and k.auto_generated_at < ^protected_floor
    )
  end

  @doc "Audit label-lookup helper: `{id, field}` for the rows `ids` names."
  def select_labels(queryable, ids, field) do
    queryable
    |> where([api_keys: k], k.id in ^ids)
    |> select([api_keys: k], {k.id, field(k, ^field)})
  end

  @doc """
  Audit owner-label lookup: `{key_id, owner label}` for `ids`, naming the member
  an API-key/MCP actor acts as — a person or a service account — the way
  `account_id` knows them. Joins the key's EXACT acting membership —
  another membership of the same person never stands in — using only its
  workspace name or contact. An INNER join: a key whose acting membership is
  gone, suspended, or in another account resolves no row, and the trail
  degrades to the key name.
  """
  def select_owner_labels(queryable, ids, account_id) do
    owner_membership =
      Emisar.Accounts.Membership.Query.authorized()
      |> Emisar.Accounts.Membership.Query.by_account_id(account_id)

    queryable
    |> where([api_keys: k], k.id in ^ids)
    |> join(:inner, [api_keys: k], m in ^owner_membership,
      on: m.id == k.created_by_membership_id,
      as: :owner_membership
    )
    |> select(
      [api_keys: k, owner_membership: m],
      {k.id,
       coalesce(
         fragment("NULLIF(BTRIM(?), '')", m.display_name),
         m.email
       )}
    )
  end

  @doc """
  Preload the (non-deleted) key this one replaced at rotation. A separate
  query, not a self-join — the `replaces` assoc's own `where` scopes it.
  """
  def with_preloaded_replaces(queryable), do: preload(queryable, :replaces)

  @doc "Load the exact account-local creator profile, including its historical tombstone."
  def with_preloaded_created_by_membership(queryable) do
    queryable
    |> with_named_binding(:created_by_membership, fn queryable, binding ->
      join(
        queryable,
        :left,
        [api_keys: k],
        member in Emisar.Accounts.Membership,
        on: k.created_by_membership_id == member.id and k.account_id == member.account_id,
        as: ^binding
      )
    end)
    |> preload([created_by_membership: member], created_by_membership: member)
  end

  # -- Pagination ------------------------------------------------------

  @impl Emisar.Repo.Query
  def cursor_fields,
    do: [{:api_keys, :desc, :inserted_at}, {:api_keys, :asc, :id}]

  @impl Emisar.Repo.Query
  def preloads, do: []

  @impl Emisar.Repo.Query
  def filters,
    do: [
      %Filter{
        name: :name,
        title: "Name",
        type: :string,
        fun: fn queryable, name ->
          {queryable, dynamic([api_keys: k], ilike(k.name, ^Like.contains(name)))}
        end
      },
      %Filter{
        name: :status,
        title: "Status",
        type: {:list, :string},
        values: [{"live", "Live"}, {"revoked", "Revoked"}],
        # Default to live keys — the connected-agents view shouldn't be cluttered
        # with dead credentials; because it's the DEFAULT, LiveTable renders it
        # un-highlighted. Operators opt into revoked (or "All") explicitly.
        default: "live",
        fun: fn queryable, statuses -> {queryable, status_dynamic(statuses)} end
      },
      # Filter by who created the key. `values` are filled in by the LiveView
      # from `owner_options/1` (only owners who actually have keys) — at RENDER
      # time, so `Repo.Filter` never sees them and the declared TYPE is the only
      # boundary check a URL-supplied id passes. `{:string, :uuid}` is that check:
      # a mangled deep link is rejected as a bad filter instead of reaching a
      # `binary_id` comparison and raising `Ecto.Query.CastError`.
      %Filter{
        name: :owner,
        title: "Owner",
        type: {:list, {:string, :uuid}},
        values: [],
        fun: fn queryable, ids ->
          {queryable, dynamic([api_keys: k], k.created_by_membership_id in ^ids)}
        end
      }
    ]

  @doc """
  One `{membership_id, local_label}` option per creating Member of a still-visible
  key, a removed one included under its own label. Compose with `for_subject/2`.
  """
  def owner_options(queryable \\ visible_to_operators()) do
    queryable
    |> join(:inner, [api_keys: k], m in Emisar.Accounts.Membership,
      on: m.id == k.created_by_membership_id and m.account_id == k.account_id,
      as: :owner_membership
    )
    |> distinct(true)
    |> select(
      [owner_membership: m],
      {m.id,
       coalesce(
         fragment("NULLIF(BTRIM(?), '')", m.display_name),
         coalesce(
           m.email,
           fragment(
             "CASE WHEN ? IS NULL THEN 'Workspace member' ELSE 'Former member' END",
             m.deleted_at
           )
         )
       )}
    )
  end

  @doc """
  `{key_id, name, owner_label, key_prefix}` options for the runs "Agent" filter
  — the keys themselves, as pickable choices. Several keys share a name (every
  "Claude Code" connection, and each rotation of one), so the owner and the
  prefix are what tell them apart. Compose with `for_subject/2`.
  """
  def options(queryable \\ visible_to_operators()) do
    queryable
    |> join(:left, [api_keys: k], m in Emisar.Accounts.Membership,
      on: m.id == k.created_by_membership_id and m.account_id == k.account_id,
      as: :option_owner
    )
    |> select(
      [api_keys: k, option_owner: m],
      {k.id, k.name,
       coalesce(
         fragment("NULLIF(BTRIM(?), '')", m.display_name),
         coalesce(
           m.email,
           fragment(
             "CASE WHEN ? IS NULL THEN 'Workspace member' ELSE 'Former member' END",
             m.deleted_at
           )
         )
       ), k.key_prefix}
    )
  end

  defp status_dynamic(statuses) do
    cond do
      "live" in statuses and "revoked" in statuses -> dynamic(true)
      "live" in statuses -> dynamic([api_keys: k], is_nil(k.revoked_at))
      "revoked" in statuses -> dynamic([api_keys: k], not is_nil(k.revoked_at))
      true -> dynamic(true)
    end
  end
end
