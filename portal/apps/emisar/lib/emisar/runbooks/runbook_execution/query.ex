defmodule Emisar.Runbooks.RunbookExecution.Query do
  use Emisar, :query
  alias Emisar.{Accounts, ApiKeys}

  def all,
    do: from(runbook_executions in Emisar.Runbooks.RunbookExecution, as: :runbook_executions)

  def by_id(queryable \\ all(), id),
    do: where(queryable, [runbook_executions: r], r.id == ^id)

  def by_account_id(queryable \\ all(), account_id),
    do: where(queryable, [runbook_executions: r], r.account_id == ^account_id)

  def by_runbook_id(queryable \\ all(), runbook_id),
    do: where(queryable, [runbook_executions: r], r.runbook_id == ^runbook_id)

  def active(queryable \\ all()),
    do: where(queryable, [runbook_executions: r], r.status == :active)

  @doc """
  Inner-join the execution's active account, idempotently. An execution whose
  account is deleted or disabled is dropped (inner join to `active/0`).
  """
  def with_joined_account(queryable) do
    with_named_binding(queryable, :account, fn queryable, binding ->
      join(
        queryable,
        :inner,
        [runbook_executions: r],
        account in ^Accounts.Account.Query.active(),
        on: r.account_id == account.id,
        as: ^binding
      )
    end)
  end

  def terminal_with_raw_inputs(queryable \\ all()) do
    where(
      queryable,
      [runbook_executions: r],
      r.status in [:succeeded, :halted, :cancelled] and not is_nil(r.inputs_raw)
    )
  end

  def select_count(queryable),
    do: select(queryable, [runbook_executions: r], count(r.id))

  def with_stages_and_items(queryable \\ all()) do
    queryable
    |> preload(
      [runbook_executions: _execution],
      stages: ^Emisar.Runbooks.ExecutionStage.Query.ordered(),
      items: ^Emisar.Runbooks.ExecutionItem.Query.ordered()
    )
  end

  @doc """
  Inner-join the execution's nondeleted runbook in its own account, and load it
  from that join. An execution whose runbook was deleted drops out, so a page
  and its count hold the same rows.
  """
  def with_joined_runbook(queryable \\ all()) do
    queryable
    |> with_named_binding(:runbook, fn queryable, binding ->
      join(
        queryable,
        :inner,
        [runbook_executions: r],
        runbook in ^Emisar.Runbooks.Runbook.Query.not_deleted(),
        on: runbook.id == r.runbook_id and runbook.account_id == r.account_id,
        as: ^binding
      )
    end)
    |> preload([runbook: runbook], runbook: runbook)
  end

  @doc """
  Everything `Emisar.Runbooks.execution_who_via/1` reads, joined explicitly and
  idempotently: the API key and the membership the execution was dispatched
  under.

  Both are scoped to the execution's own account, and the membership must be the
  recorded `initiating_membership_id` — a removed seat included, as history. A
  plain association preload cannot express that, and would happily materialize a
  membership from a different account for the projection to name someone by.
  """
  def with_attribution(queryable \\ all()) do
    queryable
    |> with_named_binding(:api_key, fn queryable, binding ->
      join(
        queryable,
        :left,
        [runbook_executions: r],
        api_key in ^ApiKeys.ApiKey.Query.not_deleted(),
        on: r.api_key_id == api_key.id and api_key.account_id == r.account_id,
        as: ^binding
      )
    end)
    |> with_named_binding(:initiating_membership, fn queryable, binding ->
      join(
        queryable,
        :left,
        [runbook_executions: r],
        membership in ^Accounts.Membership.Query.all(),
        on:
          membership.id == r.initiating_membership_id and
            membership.account_id == r.account_id,
        as: ^binding
      )
    end)
    |> preload([api_key: api_key, initiating_membership: membership],
      initiating_membership: membership,
      api_key: api_key
    )
  end

  @doc """
  A bounded page of execution ids that completed before `cutoff`, scoped to
  `account_id`. Keyed on `completed_at` — which every terminal transition
  stamps — rather than `inserted_at`, because deleting an execution cascades
  through its stages and items to the action runs beneath them: a long-running
  execution started before the cutoff can own runs that finished after it, and
  those runs answer to their own retention.
  """
  def prunable_ids(account_id, %DateTime{} = cutoff, limit) when is_integer(limit) do
    all()
    |> by_account_id(account_id)
    |> where(
      [runbook_executions: r],
      not is_nil(r.completed_at) and r.completed_at < ^cutoff
    )
    |> limit(^limit)
    |> select([runbook_executions: r], r.id)
  end

  def by_ids(queryable \\ all(), ids) when is_list(ids),
    do: where(queryable, [runbook_executions: r], r.id in ^ids)

  def ordered_by_oldest(queryable \\ all()),
    do: order_by(queryable, [runbook_executions: r], asc: r.inserted_at, asc: r.id)

  def ordered_by_least_recently_advanced(queryable \\ all()) do
    order_by(queryable, [runbook_executions: r],
      asc_nulls_first: r.last_advanced_at,
      asc: r.inserted_at,
      asc: r.id
    )
  end

  def ordered_by_recent(queryable \\ all()),
    do: order_by(queryable, [runbook_executions: r], desc: r.inserted_at, desc: r.id)

  def limit_to(queryable, limit), do: limit(queryable, ^limit)

  def lock_for_update(queryable),
    do: lock(queryable, "FOR NO KEY UPDATE")

  # Newest first, the order every execution history reads in.
  @impl Emisar.Repo.Query
  def cursor_fields,
    do: [{:runbook_executions, :desc, :inserted_at}, {:runbook_executions, :desc, :id}]
end
