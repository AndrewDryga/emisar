# An agent key's chosen expiry is final

**Rule.** The expiry an operator chooses for an MCP agent key, or the one-year default for a blank
field, is when that connection's access ends. Rotation, automatic or manual, replaces only the
secret: every successor inherits the source's `expires_at` exactly, and an expired key cannot be
rotated. Automatic rotation is triggered by the secret's age, an operator request, or an installed
successor, never by nearness to expiry. Nothing else extends a key; a connection that must outlive
its date gets a new key from a person who can sign in.

**How.** `ApiKeys.successor_attrs/1` carries `expires_at`, and `successor_opts/2` carries the lineage
and `expiry_notice_sent_at`; both rotation paths use them. `ensure_rotatable/1` refuses an expired
key. The warning before the end date, by email (`ApiKeys.Jobs.ExpiryNotices`) and in MCP
`initialize` instructions (`ApiKeys.expiry_warning/2`), points at the page that makes the
replacement: AI agents, or the service account's own new-key page.

**Why.** On 2026-11-30 four connections died together. Rotation had minted 30-day successors, which
extended access, and a 90-day lineage cap added afterwards then refused rotation without telling
anyone. Operators read the expiry field as "this runs for X days", so a successor that moves the date,
or a silent cap behind it, breaks the one promise the form makes.

**Sweep.** Any new credential successor or renewal path, and any copy that says a key "renews",
"lasts 30 days", or is "short-lived". `Emisar.ApiKeysTest` and `Emisar.ApiKeyRotationRequestsTest`
assert inherited expiry, age-based eligibility, and the expired-key refusal.
