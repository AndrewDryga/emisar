defmodule Emisar.ApiKeys.ApiKey.Changeset do
  use Emisar, :changeset
  alias Emisar.ApiKeys.ApiKey
  alias Emisar.BrowserInput

  @fields ~w[name description kind expires_at]a

  @doc """
  Validation-only changeset for the operator create form — the same casting,
  normalization and operator-field validations `create/6` applies, but it mints
  no secret and touches no DB, so the LiveView can drive `phx-change`
  validation and render inline field errors without generating a key on every
  keystroke. Submitting the same params still goes through `create/6`.
  """
  def form(attrs \\ %{}), do: cast_operator_input(%ApiKey{}, attrs)

  # `kind` is the sole capability discriminator (`:mcp` default; the audit page
  # passes `:audit_export`). The key carries no per-key authorization scope —
  # Policy + approval + the operator's own runner scope decide what it may do.
  def create(account_id, membership_id, prefix, hash, attrs, opts \\ []) do
    %ApiKey{}
    |> cast_operator_input(attrs)
    |> put_change(:account_id, account_id)
    |> put_change(:created_by_membership_id, membership_id)
    |> put_change(
      :credential_lineage_id,
      Keyword.get(opts, :credential_lineage_id, Ecto.UUID.generate())
    )
    |> put_change(:key_prefix, prefix)
    |> put_change(:key_hash, hash)
    |> validate_required([:account_id, :created_by_membership_id])
    |> unique_constraint(:key_prefix)
    |> maybe_put_default_mcp_expiry(opts)
    |> maybe_put_replaces(opts)
    |> put_change(:expiry_notice_sent_at, Keyword.get(opts, :expiry_notice_sent_at))
    |> put_issuer(Keyword.get(opts, :issued_by_membership_id), membership_id)
  end

  # Only a key issued to someone other than the member it acts as records its
  # issuer; a member's own key names no one else.
  defp put_issuer(changeset, issuer_id, issuer_id), do: changeset
  defp put_issuer(changeset, nil, _membership_id), do: changeset

  defp put_issuer(changeset, issuer_id, _membership_id) do
    changeset
    |> put_change(:issued_by_membership_id, issuer_id)
    |> foreign_key_constraint(:issued_by_membership_id)
  end

  # The one interpretation of operator-typed key attributes, so the create form
  # can never accept — or reject — what the mint would decide differently.
  defp cast_operator_input(%ApiKey{} = key, attrs) do
    attrs = BrowserInput.normalize(attrs, blank: [:description], expiry: [:expires_at])

    key
    |> cast(attrs, @fields)
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 80)
    |> validate_future_expiry()
  end

  # An expiry at or before now mints a credential that is dead on arrival —
  # `ApiKeys.key_usable?/2` refuses it on the same boundary — so the operator
  # gets a field error rather than a key nothing can authenticate with.
  defp validate_future_expiry(changeset),
    do: validate_change(changeset, :expires_at, &future_expiry_error/2)

  defp future_expiry_error(:expires_at, expires_at) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt,
      do: [],
      else: [expires_at: "must be in the future"]
  end

  # The rotation back-link is an internal opt (`put_change`, never cast) — a
  # form-castable replaces_id would let a crafted create request point the
  # first-use auto-retire at an arbitrary key.
  defp maybe_put_replaces(changeset, opts) do
    case Keyword.get(opts, :replaces_id) do
      nil -> changeset
      id -> put_change(changeset, :replaces_id, id)
    end
  end

  # Newly-minted MCP keys default to a one-year expiry when the operator gives no
  # explicit one. The expiry is when the connection's access ends
  # (`ApiKeys.key_usable?/2` enforces it): a rotation successor inherits it, so
  # rotation replaces the secret and never extends access. Audit-export tokens
  # (`kind: :audit_export`) are exempt — a log-shipping credential expiring out
  # from under a SIEM would silently break ingestion.
  @default_mcp_key_ttl_s 365 * 24 * 3_600

  # OAuth backing keys opt out (`default_expiry: false`): OAuth owns their
  # lifecycle — the refresh token's own 30-day expiry retires an abandoned
  # connection and backing-key revocation is the operator off-switch — so the
  # static-key default must NOT apply, or every OAuth MCP connection would die a
  # year after consent even while it is actively refreshing.
  defp maybe_put_default_mcp_expiry(changeset, opts) do
    if Keyword.get(opts, :default_expiry, true) do
      put_default_mcp_expiry(changeset)
    else
      changeset
    end
  end

  defp put_default_mcp_expiry(changeset) do
    if get_field(changeset, :expires_at) || get_field(changeset, :kind) == :audit_export do
      changeset
    else
      put_change(
        changeset,
        :expires_at,
        DateTime.add(DateTime.utc_now(), @default_mcp_key_ttl_s, :second)
      )
    end
  end

  def mint_quick(account_id, membership_id, prefix, hash, attrs) do
    %ApiKey{}
    |> cast(attrs, [:name])
    |> put_change(:account_id, account_id)
    |> put_change(:created_by_membership_id, membership_id)
    |> put_change(:credential_lineage_id, Ecto.UUID.generate())
    |> put_change(:key_prefix, prefix)
    |> put_change(:key_hash, hash)
    |> put_change(:auto_generated_at, DateTime.utc_now())
    |> put_default_mcp_expiry()
    |> validate_required([:account_id, :created_by_membership_id, :name])
  end

  def usage(%ApiKey{} = key) do
    # First MCP call promotes an auto-minted key to permanent (visible,
    # audit-logged). Clearing auto_generated_at is the visibility flip.
    change(key, last_used_at: DateTime.utc_now(), auto_generated_at: nil)
  end

  # The MCP `initialize` clientInfo for this key — already sanitized by the
  # caller to a small string map. Snapshotted onto runs dispatched after.
  def record_client_info(%ApiKey{} = key, info) when is_map(info),
    do: change(key, last_client_info: info)

  def record_rotation_support(%ApiKey{} = key, supported),
    do: change(key, auto_rotation_supported: supported)

  def request_rotation(%ApiKey{} = key),
    do: change(key, rotation_requested_at: key.rotation_requested_at || DateTime.utc_now())

  def rotated(%ApiKey{} = key, successor_id),
    do: change(key, rotated_to_id: successor_id, rotation_requested_at: nil)

  def mark_expiry_notice_sent(%ApiKey{} = key),
    do: change(key, expiry_notice_sent_at: DateTime.utc_now())

  def revoke(%ApiKey{} = key, by_membership_id) do
    key
    |> change(
      revoked_at: DateTime.utc_now(),
      revoked_by_membership_id: by_membership_id
    )
    |> foreign_key_constraint(:revoked_by_membership_id)
  end
end
