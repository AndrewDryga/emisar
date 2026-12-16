defmodule Emisar.Catalog.PackVersion.Query do
  use Emisar, :query

  def all,
    do: from(packs in Emisar.Catalog.PackVersion, as: :packs)

  def none(queryable), do: where(queryable, false)

  def by_id(queryable, id),
    do: where(queryable, [packs: p], p.id == ^id)

  def by_ids(queryable, ids),
    do: where(queryable, [packs: p], p.id in ^ids)

  def by_account_id(queryable, account_id),
    do: where(queryable, [packs: p], p.account_id == ^account_id)

  def by_pack_id(queryable, pack_id),
    do: where(queryable, [packs: p], p.pack_id == ^pack_id)

  def distinct_pack_ids(queryable),
    do: queryable |> distinct(true) |> select([packs: p], p.pack_id)

  def by_pack_id_and_version(queryable, pack_id, version) do
    where(queryable, [packs: p], p.pack_id == ^pack_id and p.version == ^version)
  end

  def by_pack_refs(queryable, []), do: none(queryable)

  def by_pack_refs(queryable, pack_refs) when is_list(pack_refs) do
    predicate =
      Enum.reduce(pack_refs, dynamic(false), fn {pack_id, version}, predicate ->
        dynamic(
          [packs: pack],
          ^predicate or (pack.pack_id == ^pack_id and pack.version == ^version)
        )
      end)

    where(queryable, ^predicate)
  end

  def pending(queryable \\ all()),
    do: where(queryable, [packs: p], p.trust_state == :pending)

  # Each candidate is a same-account runner currently advertising the parked
  # hash. The transaction rechecks both rows after acquiring their locks.
  def reconciliation_candidates(hashes, cursor, batch_size) do
    runners =
      Emisar.Runners.Runner.Query.not_deleted() |> Emisar.Runners.Runner.Query.not_disabled()

    pending()
    |> where(
      [packs: p],
      is_nil(p.trust_revoked_at) and is_nil(p.hash) and p.pending_hash in ^hashes
    )
    |> join(:inner, [packs: p], r in ^runners,
      as: :advertiser,
      on:
        r.account_id == p.account_id and
          fragment("jsonb_extract_path_text(?, ?, 'version')", r.packs, p.pack_id) == p.version and
          fragment("jsonb_extract_path_text(?, ?, 'hash')", r.packs, p.pack_id) == p.pending_hash
    )
    |> after_advertiser(cursor)
    |> order_by([packs: p, advertiser: r], asc: p.id, asc: r.id)
    |> select([packs: p, advertiser: r], {p.id, r.id, p.account_id})
    |> limit(^batch_size)
  end

  defp after_advertiser(query, nil), do: query

  defp after_advertiser(query, {pack_id, runner_id}) do
    where(
      query,
      [packs: p, advertiser: r],
      p.id > ^pack_id or (p.id == ^pack_id and r.id > ^runner_id)
    )
  end

  @doc "Exact trusted hashes, never the pending-hash visibility selector."
  def by_trusted_deployments(queryable, deployments) do
    {pack_ids, versions, hashes} =
      Enum.reduce(deployments, {[], [], []}, fn {pack_id, version, hash},
                                                {ids, versions, hashes} ->
        {[pack_id | ids], [version | versions], [hash | hashes]}
      end)

    where(
      queryable,
      [packs: p],
      fragment(
        "(?, ?, ?) IN (SELECT * FROM unnest(?::varchar[], ?::varchar[], ?::varchar[]))",
        p.pack_id,
        p.version,
        p.hash,
        ^pack_ids,
        ^versions,
        ^hashes
      )
    )
  end

  @doc "The persisted-manifest shape gate, without fetching its descriptors."
  def model_visible(queryable) do
    where(
      queryable,
      [packs: p],
      p.trust_state == :trusted and
        fragment("jsonb_typeof(? -> 'schema_version') = 'number'", p.trusted_manifest) and
        fragment("? ->> 'schema_version' = '1'", p.trusted_manifest) and
        fragment("jsonb_typeof(? -> 'actions') = 'object'", p.trusted_manifest)
    )
  end

  def select_model_headers(queryable, true) do
    queryable
    |> where([packs: p], fragment("jsonb_typeof(? -> 'skills') = 'array'", p.trusted_manifest))
    |> select_model_headers(false)
  end

  def select_model_headers(queryable, false) do
    select(
      queryable,
      [packs: p],
      struct(p, [:id, :pack_id, :version, :hash, :trust_state, :retirement_overridden_at])
    )
  end

  @doc "Trusted rows with no retirement override — the retired-blocked badge read."
  def trusted_unoverridden(queryable \\ all()) do
    where(
      queryable,
      [packs: p],
      p.trust_state == :trusted and is_nil(p.retirement_overridden_at)
    )
  end

  @doc """
  Load only the columns a retirement decision turns on. The verdict needs a
  baseline comparison this query can't express, so the rows still come back —
  but every console page's nav badge counts them, and the full row carries the
  pack's whole trusted manifest.
  """
  def select_decision_fields(queryable) do
    select(
      queryable,
      [packs: p],
      struct(p, [:id, :trust_state, :retirement_overridden_at, :pack_id, :version])
    )
  end

  @doc """
  Load every column except `trusted_manifest` — the console's browse read. The
  manifest is a complete per-version descriptor snapshot (the table's heaviest
  column) that only a pending review's diff consumes; the console re-reads
  those few rows whole by id.
  """
  def select_without_manifest(queryable) do
    fields = Emisar.Catalog.PackVersion.__schema__(:fields) -- [:trusted_manifest]
    select(queryable, [packs: p], struct(p, ^fields))
  end

  def by_pack_ids(queryable \\ all(), pack_ids),
    do: where(queryable, [packs: p], p.pack_id in ^pack_ids)

  def by_versions(queryable \\ all(), versions),
    do: where(queryable, [packs: p], p.version in ^versions)

  def last_seen_before(queryable \\ all(), cutoff),
    do: where(queryable, [packs: p], p.last_seen_at < ^cutoff)

  def ordered_by_pack(queryable \\ all()),
    do: order_by(queryable, [packs: p], asc: p.pack_id, asc: p.version)

  @doc "Audit label-lookup helper for pack-version targets."
  def select_audit_labels(queryable, ids) do
    queryable
    |> where([packs: p], p.id in ^ids)
    |> select([packs: p], {p.id, p.pack_id, p.version})
  end

  def limit_to(queryable, limit), do: limit(queryable, ^limit)

  def after_retention_cursor(queryable, nil), do: queryable

  def after_retention_cursor(queryable, {pack_id, version}) do
    where(
      queryable,
      [packs: p],
      fragment("(?, ?) > (?::varchar, ?::varchar)", p.pack_id, p.version, ^pack_id, ^version)
    )
  end

  def retention_batch(queryable, limit) do
    # The existing account/pack/version unique index provides both the seek
    # and the order. Retention needs a stable traversal, not semver ordering.
    queryable
    |> ordered_by_pack()
    |> limit_to(limit)
    |> select_retention_fields()
  end

  def select_retention_fields(queryable) do
    select(
      queryable,
      [packs: p],
      struct(p, [:id, :account_id, :pack_id, :version, :hash, :pending_hash])
    )
  end

  @doc """
  Row lock for the trust/reject re-read (`FOR NO KEY UPDATE`) so a
  concurrent Trust and Reject on the same row serialize instead of the
  loser updating a row the winner already flipped or deleted.
  """
  def lock_for_update(queryable),
    do: lock(queryable, "FOR NO KEY UPDATE")

  @doc "The exact override author's local history, including tombstones, never a replacement seat."
  def with_retirement_override_label(queryable) do
    queryable
    |> with_named_binding(:retirement_override_member, fn queryable, binding ->
      join(
        queryable,
        :left,
        [packs: p],
        # Tombstones are display history only, not live authority.
        member in ^Emisar.Accounts.Membership.Query.all(),
        on:
          p.retirement_overridden_by_membership_id == member.id and
            p.account_id == member.account_id,
        as: ^binding
      )
    end)
    |> select_merge([retirement_override_member: member], %{
      retirement_override_label:
        coalesce(fragment("NULLIF(BTRIM(?), '')", member.display_name), member.email)
    })
  end

  # -- Pagination ------------------------------------------------------

  @impl Emisar.Repo.Query
  def cursor_fields,
    do: [{:packs, :asc, :pack_id}, {:packs, :asc, :version}, {:packs, :asc, :id}]
end
