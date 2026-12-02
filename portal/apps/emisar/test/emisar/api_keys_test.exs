defmodule Emisar.ApiKeysTest do
  use Emisar.DataCase, async: true
  alias Ecto.Multi
  alias Emisar.{Accounts, ApiKeys, Audit, Crypto, Repo, RequestContext}
  alias Emisar.ApiKeys.{ApiKey, DeviceGrant}
  alias Emisar.Auth.Subject
  alias Emisar.Fixtures

  defp owner_subject_pair do
    account = Fixtures.Accounts.create_account()

    member = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

    {member, account, Fixtures.Subjects.subject_for(member)}
  end

  defp member_subject(account, role) do
    membership =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: Atom.to_string(role)
      )

    Fixtures.Subjects.subject_for(membership)
  end

  # The lifecycle classifiers read the struct only, so they're exercised on
  # plain structs — the salient lifecycle fields stay inline in each test.
  defp build_key(fields \\ []) do
    struct!(
      %ApiKey{
        name: "agent",
        kind: :mcp,
        key_prefix: "emk-aa11bb22",
        created_by_membership_id: Ecto.UUID.generate(),
        last_client_info: %{}
      },
      fields
    )
  end

  describe "api_key_filters/0" do
    test "carries the Agents table's filters in panel order" do
      assert Enum.map(ApiKeys.api_key_filters(), & &1.name) == [:name, :status, :owner]
    end
  end

  describe "list_api_keys_for_account/2" do
    test "lists the account's :mcp keys, hiding audit-export tokens" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, _raw, agent_key} =
        ApiKeys.create_key(%{name: "agent"}, subject)

      {:ok, _raw, _export_key} =
        ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject)

      assert {:ok, [visible], _} = ApiKeys.list_api_keys_for_account(subject)
      assert visible.id == agent_key.id
    end

    test "the exact creator profile is preloaded when asked for via :preload" do
      {owner, _account, subject} = owner_subject_pair()
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "agent"}, subject)

      assert {:ok, [preloaded], _} =
               ApiKeys.list_api_keys_for_account(subject, preload: [:created_by_membership])

      assert preloaded.created_by_membership.id == subject.membership_id
      assert preloaded.created_by_membership.email == owner.email
    end

    test "a subject without view_api_keys is refused with :unauthorized" do
      # Every membership role holds view_api_keys, so the refusal branch
      # needs a subject stripped of the permission entirely.
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.list_api_keys_for_account(subject) == {:error, :unauthorized}
    end

    test "an owner of account B never sees account A's keys (cross-account isolation)" do
      {_owner_a, _account_a, subject_a} = owner_subject_pair()

      {:ok, _raw, _key} =
        ApiKeys.create_key(%{name: "a-key"}, subject_a)

      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert {:ok, [], _} = ApiKeys.list_api_keys_for_account(subject_b)
    end
  end

  describe "summarize_agent_posture/1" do
    test "reads every visible key, not one page, and counts only usable ones" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      now = DateTime.utc_now()
      called = now |> DateTime.add(-3_600, :second) |> DateTime.truncate(:microsecond)

      {:ok, _raw, oldest} = ApiKeys.create_key(%{name: "oldest live"}, subject)
      {:ok, _raw, _never} = ApiKeys.create_key(%{name: "never called"}, subject)
      {:ok, _raw, expired} = ApiKeys.create_key(%{name: "expired"}, subject)
      set_key(oldest, last_used_at: called)
      set_key(expired, last_used_at: now, expires_at: DateTime.add(now, -1, :second))

      # Twenty newer dead keys fill the first list page on their own.
      for n <- 1..20 do
        {:ok, _raw, key} = ApiKeys.create_key(%{name: "revoked #{n}"}, subject)
        set_key(key, last_used_at: now, revoked_at: now)
      end

      assert {:ok, posture} = ApiKeys.summarize_agent_posture(subject)
      assert posture.live == 2
      assert posture.connected == 1
      assert posture.active_today == 1
      assert DateTime.compare(posture.last_call_at, called) == :eq
    end

    test "a subject without view_api_keys is refused with :unauthorized" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.summarize_agent_posture(subject) == {:error, :unauthorized}
    end

    test "never counts another account's keys" do
      {_owner_a, _account_a, subject_a} = owner_subject_pair()
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "a-key"}, subject_a)
      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert {:ok, %{live: 0, connected: 0, active_today: 0, last_call_at: nil}} =
               ApiKeys.summarize_agent_posture(subject_b)
    end
  end

  describe "list_key_owner_options/1 + the owner filter" do
    test "an unnamed active member is not described as a former member" do
      member =
        Fixtures.Memberships.create_membership(
          role: "owner",
          display_name: nil,
          email: nil
        )

      subject = Fixtures.Subjects.subject_for(member)
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "agent"}, subject)
      assert ApiKeys.list_key_owner_options(subject) == {:ok, [{member.id, "Workspace member"}]}
    end

    test "a rejoined member is a new owner choice; each key keeps its exact historical profile" do
      {_owner, account, reader} = Fixtures.Subjects.owner_subject(%{plan: "team"})

      member =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator",
          display_name: "First Membership"
        )

      {:ok, _raw, old_key} =
        ApiKeys.create_key(%{name: "old agent"}, Fixtures.Subjects.subject_for(member))

      assert {:ok, _} = Accounts.delete_membership(member, reader)

      # The same address joins again as a new Member; the removed seat's keys
      # keep naming the seat that minted them.
      rejoined =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator",
          email: member.email,
          display_name: "Rejoined Member"
        )

      {:ok, _raw, new_key} =
        ApiKeys.create_key(%{name: "new agent"}, Fixtures.Subjects.subject_for(rejoined))

      assert {:ok, options} = ApiKeys.list_key_owner_options(reader)

      assert Enum.sort(options) ==
               Enum.sort([{member.id, "First Membership"}, {rejoined.id, "Rejoined Member"}])

      assert {:ok, [key], _} =
               ApiKeys.list_api_keys_for_account(reader,
                 filter: [owner: [rejoined.id], status: ["live", "revoked"]]
               )

      assert key.id == new_key.id

      assert {:ok, keys, _} =
               ApiKeys.list_api_keys_for_account(reader,
                 filter: [owner: [member.id, rejoined.id], status: ["live", "revoked"]],
                 preload: [:created_by_membership]
               )

      assert Map.new(keys, &{&1.id, &1.created_by_membership.display_name}) == %{
               old_key.id => "First Membership",
               new_key.id => "Rejoined Member"
             }

      assert Repo.reload!(old_key).revoked_at
    end

    test "a local name stays readable without a contact email" do
      member =
        Fixtures.Memberships.create_membership(
          role: "owner",
          display_name: "Directory Operator",
          email: nil
        )

      subject = Fixtures.Subjects.subject_for(member)
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "agent"}, subject)

      assert ApiKeys.list_key_owner_options(subject) ==
               {:ok, [{member.id, "Directory Operator"}]}
    end

    test "returns the distinct creators of the account's visible (non-audit) keys" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, _raw, _k1} = ApiKeys.create_key(%{name: "a"}, subject)
      {:ok, _raw, _k2} = ApiKeys.create_key(%{name: "b"}, subject)
      # An audit-export key is on the audit list, not agents — its creator isn't
      # an agents "owner".
      {:ok, _raw, _siem} = ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject)

      assert ApiKeys.list_key_owner_options(subject) ==
               {:ok, [{subject.membership_id, "Test User"}]}
    end

    test "the owner filter narrows to a creator's keys; another account sees none" do
      {_owner, _account, subject} = owner_subject_pair()
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "mine"}, subject)

      assert {:ok, [key], _} =
               ApiKeys.list_api_keys_for_account(subject,
                 filter: [owner: [subject.membership_id]]
               )

      assert key.name == "mine"

      # A different creator id → nothing.
      assert {:ok, [], _} =
               ApiKeys.list_api_keys_for_account(subject, filter: [owner: [Ecto.UUID.generate()]])

      # Cross-account: B's owner options never include A's creator.
      {_owner_b, _account_b, subject_b} = owner_subject_pair()
      assert ApiKeys.list_key_owner_options(subject_b) == {:ok, []}
    end

    # The owner options are filled in at render time and never validated, so the
    # declared TYPE is the only boundary a URL-supplied id passes. A mangled
    # `?owner[]=…` must come back as a bad filter, not as an `Ecto.Query.CastError`
    # 500 from a `binary_id` comparison.
    test "the owner filter rejects a non-UUID instead of raising" do
      {_owner, _account, subject} = owner_subject_pair()

      assert {:error, {:invalid_type, metadata}} =
               ApiKeys.list_api_keys_for_account(subject, filter: [owner: ["zzz"]])

      assert metadata[:name] == :owner
    end

    test "a subject without view_api_keys permission is refused" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.list_key_owner_options(subject) == {:error, :unauthorized}
    end
  end

  describe "list_key_options/1" do
    test "returns each agent key with its owner and prefix, revoked included" do
      {owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, _raw, live_key} =
        ApiKeys.create_key(%{name: "live"}, subject)

      {:ok, _raw, retired_key} =
        ApiKeys.create_key(%{name: "retired"}, subject)

      # Revoked keys stay pickable — their run history is exactly what an
      # operator filters for. Audit-export tokens never create runs, so they
      # are not an Agent option.
      {:ok, _} = ApiKeys.revoke_api_key(retired_key, subject)
      {:ok, _raw, _siem} = ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject)

      assert {:ok, options} = ApiKeys.list_key_options(subject)

      # Keys share names, so the owner and prefix are what tell them apart.
      owner_label = owner.display_name || owner.email

      assert Enum.sort(options) ==
               Enum.sort([
                 {live_key.id, "live", owner_label, live_key.key_prefix},
                 {retired_key.id, "retired", owner_label, retired_key.key_prefix}
               ])
    end

    test "cross-account — B's options never include A's keys; a viewer can read" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "mine"}, subject)

      {_owner_b, _account_b, subject_b} = owner_subject_pair()
      assert ApiKeys.list_key_options(subject_b) == {:ok, []}

      viewer = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      viewer_subject = Fixtures.Subjects.subject_for(viewer)
      assert {:ok, [{_id, "mine", _owner, _prefix}]} = ApiKeys.list_key_options(viewer_subject)
    end

    test "a subject without view_api_keys permission is refused" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.list_key_options(subject) == {:error, :unauthorized}
    end
  end

  describe "list_key_usage_timestamps/2" do
    test "returns only id and last-used time for the requested visible agent keys" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, used_key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {_raw, unused_key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      used_key = Fixtures.ApiKeys.mark_used(used_key)

      assert {:ok, usage} =
               ApiKeys.list_key_usage_timestamps([used_key.id, unused_key.id], subject)

      assert Enum.sort(usage) ==
               Enum.sort([{used_key.id, used_key.last_used_at}, {unused_key.id, nil}])
    end

    test "cross-account ids and non-agent keys are omitted" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, agent_key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      {_other_owner, other_account, _other_subject} = owner_subject_pair()
      {_raw, foreign_key} = Fixtures.ApiKeys.create_api_key(account_id: other_account.id)

      assert ApiKeys.list_key_usage_timestamps([foreign_key.id], subject) == {:ok, []}
      assert {:ok, [{agent_id, nil}]} = ApiKeys.list_key_usage_timestamps([agent_key.id], subject)
      assert agent_id == agent_key.id
    end

    test "a subject without view_api_keys permission is refused" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.list_key_usage_timestamps([], subject) == {:error, :unauthorized}
    end
  end

  describe "list_member_key_expirations/2" do
    test "summarizes every key for each requested membership without loading credentials" do
      account = Fixtures.Accounts.create_account()
      user = Fixtures.Memberships.create_membership(account_id: account.id, role: :owner)
      subject = Fixtures.Subjects.subject_for(user)
      now = DateTime.utc_now()
      early = DateTime.add(now, 3600, :second)
      late = DateTime.add(now, 7200, :second)
      attrs = %{account_id: account.id, created_by_membership_id: user.id}
      {_raw, first} = Fixtures.ApiKeys.create_api_key(Map.put(attrs, :expires_at, early))
      {_raw, hidden} = Fixtures.ApiKeys.create_api_key(Map.put(attrs, :expires_at, late))
      Fixtures.ApiKeys.mark_auto_generated(hidden)

      assert ApiKeys.list_member_key_expirations([first.created_by_membership_id], subject) ==
               {:ok,
                %{first.created_by_membership_id => %{latest_expiry: late, non_expiring?: false}}}
    end

    test "includes OAuth backing keys and the latest rotation replacement" do
      account = Fixtures.Accounts.create_account()
      subject = member_subject(account, :operator)
      {:ok, _raw, source} = ApiKeys.create_key(%{name: "rotating"}, subject)
      {:ok, _raw, successor} = ApiKeys.rotate_api_key(source, subject)
      Fixtures.ApiKeys.backdate_api_key_expiry(source)

      assert ApiKeys.list_member_key_expirations([subject.membership_id], subject) ==
               {:ok,
                %{
                  subject.membership_id => %{
                    latest_expiry: successor.expires_at,
                    non_expiring?: false
                  }
                }}

      assert {:ok, _key} =
               ApiKeys.create_backing_key(account.id, subject.membership_id, "OAuth")

      assert ApiKeys.list_member_key_expirations([subject.membership_id], subject) ==
               {:ok,
                %{
                  subject.membership_id => %{
                    latest_expiry: successor.expires_at,
                    non_expiring?: true
                  }
                }}
    end

    test "excludes revoked, deleted, unbound, foreign-workspace and audit-export keys" do
      account = Fixtures.Accounts.create_account()
      Fixtures.Accounts.create_subscription(account, "team")
      user = Fixtures.Memberships.create_membership(account_id: account.id, role: :owner)
      subject = Fixtures.Subjects.subject_for(user)
      attrs = %{account_id: account.id, created_by_membership_id: user.id}
      {_raw, revoked} = Fixtures.ApiKeys.create_api_key(attrs)
      {_raw, deleted} = Fixtures.ApiKeys.create_api_key(attrs)
      {_raw, unbound} = Fixtures.ApiKeys.create_api_key(attrs)
      {_raw, _export} = Fixtures.ApiKeys.create_api_key(Map.put(attrs, :kind, :audit_export))
      Fixtures.ApiKeys.mark_revoked(revoked)
      Fixtures.ApiKeys.mark_deleted(deleted)
      Fixtures.ApiKeys.force_membership_unbound(unbound)
      {_raw, foreign} = Fixtures.ApiKeys.create_api_key()
      ids = [revoked.created_by_membership_id, foreign.created_by_membership_id, nil]

      assert ApiKeys.list_member_key_expirations(ids, subject) == {:ok, %{}}
    end

    test "keeps expired-only summaries so time-based availability can be evaluated" do
      account = Fixtures.Accounts.create_account()
      user = Fixtures.Memberships.create_membership(account_id: account.id, role: :owner)
      subject = Fixtures.Subjects.subject_for(user)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(account_id: account.id, created_by_membership_id: user.id)

      expired = Fixtures.ApiKeys.backdate_api_key_expiry(key)

      assert ApiKeys.list_member_key_expirations([key.created_by_membership_id], subject) ==
               {:ok,
                %{
                  key.created_by_membership_id => %{
                    latest_expiry: expired.expires_at,
                    non_expiring?: false
                  }
                }}
    end

    test "validates, deduplicates and bounds membership ids before the read" do
      account = Fixtures.Accounts.create_account()

      subject =
        Fixtures.Subjects.subject_for(
          Fixtures.Memberships.create_membership(account_id: account.id, role: :owner)
        )

      {_raw, included} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {_raw, omitted} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      ids = [nil, "invalid", included.created_by_membership_id, included.created_by_membership_id]

      ids =
        ids ++
          Enum.map(1..99, fn _ -> Ecto.UUID.generate() end) ++ [omitted.created_by_membership_id]

      assert {:ok, expirations} = ApiKeys.list_member_key_expirations(ids, subject)
      assert Map.keys(expirations) == [included.created_by_membership_id]
      assert ApiKeys.list_member_key_expirations([], subject) == {:ok, %{}}
    end

    test "permission is required even for an empty batch" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.list_member_key_expirations([], subject) == {:error, :unauthorized}
    end
  end

  describe "member_keys_usable?/2" do
    test "expiry is strict, missing keys are unavailable, and OAuth keeps a mixed group usable" do
      now = ~U[2026-09-08 12:00:00Z]
      expiry = DateTime.add(now, 1, :second)

      assert ApiKeys.member_keys_usable?(%{latest_expiry: expiry, non_expiring?: false}, now)
      refute ApiKeys.member_keys_usable?(%{latest_expiry: now, non_expiring?: false}, now)
      refute ApiKeys.member_keys_usable?(%{latest_expiry: now, non_expiring?: false}, expiry)
      refute ApiKeys.member_keys_usable?(nil, now)
      assert ApiKeys.member_keys_usable?(%{latest_expiry: nil, non_expiring?: true}, now)
      assert ApiKeys.member_keys_usable?(%{latest_expiry: now, non_expiring?: true}, expiry)
    end
  end

  describe "list_audit_export_keys_for_account/2" do
    test "audit-export tokens land on the audit list, never the agents list" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, _raw, agent_key} =
        ApiKeys.create_key(%{name: "agent"}, subject)

      {:ok, _raw, export_key} =
        ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject)

      # The split is the explicit `kind`, no longer inferred from scope.
      assert agent_key.kind == :mcp
      assert export_key.kind == :audit_export

      assert {:ok, [agents_visible], _} = ApiKeys.list_api_keys_for_account(subject)
      assert agents_visible.id == agent_key.id

      assert {:ok, [export_visible], _} = ApiKeys.list_audit_export_keys_for_account(subject)
      assert export_visible.id == export_key.id
    end

    test "a subject without view_api_keys is refused with :unauthorized" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      assert ApiKeys.list_audit_export_keys_for_account(subject) == {:error, :unauthorized}
    end

    test "an owner of account B never sees account A's export tokens (cross-account isolation)" do
      {_owner_a, account_a, subject_a} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account_a, "team")
      {:ok, _raw, _key} = ApiKeys.create_key(%{name: "a-siem", kind: :audit_export}, subject_a)

      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert {:ok, [], _} = ApiKeys.list_audit_export_keys_for_account(subject_b)
    end
  end

  describe "list filters" do
    test "status filter separates live from revoked keys" do
      {_owner, _a, subject} = owner_subject_pair()

      {:ok, _raw, _live} =
        ApiKeys.create_key(%{name: "live-one"}, subject)

      {:ok, _raw, revoked} =
        ApiKeys.create_key(%{name: "dead-one"}, subject)

      {:ok, _} = ApiKeys.revoke_api_key(revoked, subject)

      {:ok, live_only, _} =
        ApiKeys.list_api_keys_for_account(subject, filter: [status: ["live"]])

      assert Enum.map(live_only, & &1.name) == ["live-one"]

      {:ok, revoked_only, _} =
        ApiKeys.list_api_keys_for_account(subject, filter: [status: ["revoked"]])

      assert Enum.map(revoked_only, & &1.name) == ["dead-one"]
    end

    test "name filter searches by case-insensitive substring" do
      {_owner, _a, subject} = owner_subject_pair()

      {:ok, _raw, _} =
        ApiKeys.create_key(%{name: "Claude Desktop"}, subject)

      {:ok, _raw, _} = ApiKeys.create_key(%{name: "Cursor"}, subject)

      {:ok, matched, _} = ApiKeys.list_api_keys_for_account(subject, filter: [name: "claude"])
      assert Enum.map(matched, & &1.name) == ["Claude Desktop"]
    end
  end

  describe "fetch_api_key_by_id/3" do
    test "returns the key inside the subject's account" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      assert {:ok, fetched} = ApiKeys.fetch_api_key_by_id(key.id, subject)
      assert fetched.id == key.id
    end

    test "rejects a subject without view_api_keys permission" do
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      assert ApiKeys.fetch_api_key_by_id(key.id, subject) == {:error, :unauthorized}
    end

    test "an owner of account B cannot fetch account A's key (cross-account → :not_found)" do
      account_a = Fixtures.Accounts.create_account()
      {_raw, key_a} = Fixtures.ApiKeys.create_api_key(account_id: account_a.id)

      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert ApiKeys.fetch_api_key_by_id(key_a.id, subject_b) == {:error, :not_found}
    end

    test "a malformed id is a clean :not_found, not a cast crash" do
      {_owner, _account, subject} = owner_subject_pair()
      assert ApiKeys.fetch_api_key_by_id("not-a-uuid", subject) == {:error, :not_found}
    end
  end

  describe "owner_labels_for_ids/2" do
    test "names the minter the way the key's own account knows them" do
      account = Fixtures.Accounts.create_account()
      other_account = Fixtures.Accounts.create_account()

      membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner",
          display_name: "Ada Lovelace"
        )

      other_membership =
        Fixtures.Memberships.create_membership(
          account_id: other_account.id,
          email: membership.email,
          role: "owner"
        )

      Fixtures.Memberships.sync_display_name(membership, "Ada from Ops")
      Fixtures.Memberships.sync_display_name(other_membership, "Ada from Staging")

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: membership.id
        )

      assert ApiKeys.owner_labels_for_ids([key.id], account.id) == %{key.id => "Ada from Ops"}
    end

    test "a blank local name falls back only to the local contact" do
      account = Fixtures.Accounts.create_account()

      unnamed_membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner",
          display_name: "   "
        )

      named_membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner",
          display_name: "Grace Hopper"
        )

      Fixtures.Memberships.sync_display_name(named_membership, "   ")

      {_raw, named_key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: named_membership.id
        )

      {_raw, unnamed_key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: unnamed_membership.id
        )

      assert ApiKeys.owner_labels_for_ids([named_key.id, unnamed_key.id], account.id) ==
               %{
                 named_key.id => named_membership.email,
                 unnamed_key.id => unnamed_membership.email
               }
    end

    test "a soft-deleted or suspended membership resolves no owner label" do
      account = Fixtures.Accounts.create_account()

      departed_membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner"
        )

      suspended_membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner"
        )

      {_raw, departed_key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: departed_membership.id
        )

      {_raw, suspended_key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: suspended_membership.id
        )

      Fixtures.Memberships.mark_membership_as_deleted(departed_membership)
      Fixtures.Memberships.suspend_membership(suspended_membership)

      assert ApiKeys.owner_labels_for_ids([departed_key.id, suspended_key.id], account.id) == %{}
    end

    test "a key minted in another account resolves no label here" do
      account = Fixtures.Accounts.create_account()
      other_account = Fixtures.Accounts.create_account()

      member =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner",
          display_name: "Ada Lovelace"
        )

      namesake =
        Fixtures.Memberships.create_membership(
          account_id: other_account.id,
          email: member.email,
          role: "owner",
          display_name: "Ada Lovelace"
        )

      {_raw, other_key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: other_account.id,
          created_by_membership_id: namesake.id
        )

      assert ApiKeys.owner_labels_for_ids([other_key.id], account.id) == %{}
    end

    test "nil and duplicate ids are normalized; no ids means no lookup" do
      account = Fixtures.Accounts.create_account()

      user =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner",
          display_name: "Ada Lovelace"
        )

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(account_id: account.id, created_by_membership_id: user.id)

      assert ApiKeys.owner_labels_for_ids([], account.id) == %{}

      assert ApiKeys.owner_labels_for_ids([nil, key.id, key.id], account.id) ==
               %{key.id => "Ada Lovelace"}
    end
  end

  describe "key_facts/2" do
    test "the activity ladder turns over exactly at 5 minutes and 24 hours" do
      now = ~U[2026-08-02 12:00:00.000000Z]

      assert ApiKeys.key_facts(build_key(last_used_at: DateTime.add(now, -300, :second)), now).activity ==
               :active

      assert ApiKeys.key_facts(build_key(last_used_at: DateTime.add(now, -301, :second)), now).activity ==
               :idle

      assert ApiKeys.key_facts(build_key(last_used_at: DateTime.add(now, -24, :hour)), now).activity ==
               :idle

      assert ApiKeys.key_facts(build_key(last_used_at: DateTime.add(now, -86_401, :second)), now).activity ==
               :dormant
    end

    test "a key no client has authenticated with is never used" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      facts = ApiKeys.key_facts(build_key(), now)

      assert facts.activity == :never_used
      refute facts.used?
    end

    test "revocation wins over a call that just landed" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      facts = ApiKeys.key_facts(build_key(last_used_at: now, revoked_at: now), now)

      assert facts.activity == :revoked
      assert facts.revoked?
      refute facts.usable?
      refute facts.rotatable?
    end

    test "expiry exactly at now is already dead; a second later the key is live" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      dead = ApiKeys.key_facts(build_key(expires_at: now), now)
      live = ApiKeys.key_facts(build_key(expires_at: DateTime.add(now, 1, :second)), now)

      assert dead.expiry == :expired
      refute dead.usable?
      assert live.expiry == :expiring_soon
      assert live.usable?
    end

    test "the expiring-soon horizon is exclusive at 7 days" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      horizon = DateTime.add(now, 7, :day)

      assert ApiKeys.key_facts(build_key(expires_at: horizon), now).expiry == :current

      assert ApiKeys.key_facts(build_key(expires_at: DateTime.add(horizon, -1, :second)), now).expiry ==
               :expiring_soon

      assert ApiKeys.key_facts(build_key(), now).expiry == :none
    end

    test "the reported client is the title, else the name, and never a blank" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      titled = build_key(last_client_info: %{"title" => "Claude Code", "name" => "claude-code"})
      named = build_key(last_client_info: %{"name" => "claude-code"})
      blank = build_key(last_client_info: %{"title" => ""})

      assert ApiKeys.key_facts(titled, now).reported_client == "Claude Code"
      assert ApiKeys.key_facts(named, now).reported_client == "claude-code"
      assert is_nil(ApiKeys.key_facts(blank, now).reported_client)
      assert is_nil(ApiKeys.key_facts(build_key(), now).reported_client)
    end

    test "a client that only echoes the key's name is not a distinct fact" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      # "Claude Code" and "claude-code" differ only in case and separators.
      echo = build_key(name: "Claude Code", last_client_info: %{"name" => "claude-code"})
      distinct = build_key(name: "prod-mcp", last_client_info: %{"name" => "claude-code"})

      assert is_nil(ApiKeys.key_facts(echo, now).distinct_client)
      assert ApiKeys.key_facts(distinct, now).distinct_client == "claude-code"
    end

    test "rotation is pending only while the replaced key is still usable" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      replaced_id = Ecto.UUID.generate()
      usable_ancestor = build_key(id: replaced_id, key_prefix: "emk-old11111")
      expired_ancestor = struct!(usable_ancestor, expires_at: now)
      revoked_ancestor = struct!(usable_ancestor, revoked_at: now)

      pending =
        build_key(replaces_id: replaced_id, replaces: usable_ancestor)
        |> ApiKeys.key_facts(now)

      assert pending.rotation == :swap_pending
      assert pending.replaced_key_prefix == "emk-old11111"

      settled_expired =
        build_key(replaces_id: replaced_id, replaces: expired_ancestor)
        |> ApiKeys.key_facts(now)

      settled_revoked =
        build_key(replaces_id: replaced_id, replaces: revoked_ancestor)
        |> ApiKeys.key_facts(now)

      assert settled_expired.rotation == :settled
      assert settled_revoked.rotation == :settled

      never_rotated = ApiKeys.key_facts(build_key(), now)
      assert never_rotated.rotation == :none
      assert is_nil(never_rotated.replaced_key_prefix)
    end

    test "the bridge version comes from the reported client info" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      bridged = build_key(last_client_info: %{"bridge_version" => "0.4.1"})

      assert ApiKeys.key_facts(bridged, now).bridge_version == "0.4.1"
      assert is_nil(ApiKeys.key_facts(build_key(), now).bridge_version)
    end

    test "a non-expiring MCP key is OAuth-backed and cannot be rotated" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      backing = ApiKeys.key_facts(build_key(), now)
      operator_minted = ApiKeys.key_facts(build_key(expires_at: DateTime.add(now, 30, :day)), now)

      assert backing.oauth_backing?
      refute backing.rotatable?
      refute operator_minted.oauth_backing?
      assert operator_minted.rotatable?
    end
  end

  describe "with_bridge_compatibility/2" do
    test "a blocked bridge takes over the row's status, leaving activity intact" do
      now = ~U[2026-08-02 12:00:00.000000Z]

      facts =
        build_key(last_used_at: now)
        |> ApiKeys.key_facts(now)
        |> ApiKeys.with_bridge_compatibility(:unsupported)

      assert facts.status == :unsupported
      assert facts.activity == :active
    end

    test "operator intent wins — a revoked key stays revoked" do
      now = ~U[2026-08-02 12:00:00.000000Z]

      facts =
        build_key(last_used_at: now, revoked_at: now)
        |> ApiKeys.key_facts(now)
        |> ApiKeys.with_bridge_compatibility(:unsupported)

      assert facts.status == :revoked
    end

    test "every other compatibility status leaves the liveness word alone" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      facts = ApiKeys.key_facts(build_key(last_used_at: now), now)

      for compatibility <- [:supported, :outdated, :unknown] do
        assert ApiKeys.with_bridge_compatibility(facts, compatibility).status == :active
      end
    end
  end

  describe "summarize_key_facts/1" do
    test "counts and the newest call come only from still-usable keys" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      newest_usable_call = DateTime.add(now, -60, :second)

      keys = [
        build_key(last_used_at: newest_usable_call),
        build_key(last_used_at: DateTime.add(now, -6, :hour)),
        build_key(last_used_at: DateTime.add(now, -3, :day)),
        build_key(),
        # Both dead, and both called more recently than any live key.
        build_key(last_used_at: now, revoked_at: now),
        build_key(last_used_at: now, expires_at: now)
      ]

      summary = keys |> Enum.map(&ApiKeys.key_facts(&1, now)) |> ApiKeys.summarize_key_facts()

      assert summary.total == 6
      assert summary.live == 4
      assert summary.connected == 3
      assert summary.activity == %{active: 1, idle: 1, dormant: 1, never_used: 1}
      assert summary.active_today == 2
      assert summary.last_call_at == newest_usable_call
    end

    test "a call exactly 24 hours ago still counts as active today" do
      now = ~U[2026-08-02 12:00:00.000000Z]
      facts = ApiKeys.key_facts(build_key(last_used_at: DateTime.add(now, -24, :hour)), now)
      summary = ApiKeys.summarize_key_facts([facts])

      assert summary.activity.idle == 1
      assert summary.active_today == 1
    end

    test "an empty page keeps the fixed shape at zero" do
      assert ApiKeys.summarize_key_facts([]) == %{
               total: 0,
               live: 0,
               connected: 0,
               active_today: 0,
               last_call_at: nil,
               activity: %{active: 0, idle: 0, dormant: 0, never_used: 0}
             }
    end
  end

  describe "key_usable?/2" do
    test "a membership-bound, unexpired key is usable" do
      now = ~U[2026-08-02 12:00:00.000000Z]

      assert ApiKeys.key_usable?(build_key(), now)
      assert ApiKeys.key_usable?(build_key(expires_at: DateTime.add(now, 1, :second)), now)
    end

    test "an unbound, deleted, revoked or expired key is not" do
      now = ~U[2026-08-02 12:00:00.000000Z]

      refute ApiKeys.key_usable?(build_key(created_by_membership_id: nil), now)
      refute ApiKeys.key_usable?(build_key(deleted_at: now), now)
      refute ApiKeys.key_usable?(build_key(revoked_at: now), now)
      refute ApiKeys.key_usable?(build_key(expires_at: now), now)
    end
  end

  describe "change_key/1" do
    test "validates the form fields without touching the DB" do
      assert %Ecto.Changeset{} = changeset = ApiKeys.change_key(%{name: "ci"})
      assert changeset.valid?

      # Scope validation belongs to create_key/2; the form only gates the
      # operator-typed fields.
      refute ApiKeys.change_key(%{}).valid?
      refute ApiKeys.change_key(%{name: String.duplicate("x", 81)}).valid?
    end

    test "reads the create form's raw browser params, same as create_key/2" do
      params = %{"name" => "ci", "description" => "  ", "expires_at" => "2099-12-25T10:30"}

      changeset = ApiKeys.change_key(params)

      assert changeset.valid?
      assert changeset.changes == %{name: "ci", expires_at: ~U[2099-12-25 10:30:00.000000Z]}
    end

    test "an expired or malformed expiry is a field error the form can render" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      expired = ApiKeys.change_key(%{name: "ci", expires_at: past})
      malformed = ApiKeys.change_key(%{"name" => "ci", "expires_at" => "25/12/2030"})

      assert "must be in the future" in errors_on(expired).expires_at
      assert "is invalid" in errors_on(malformed).expires_at
    end
  end

  describe "create_key/2" do
    test "the prefix carries the kind: agent keys emk-, audit-export tokens emk-export-" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, agent_raw, _agent_key} = ApiKeys.create_key(%{name: "agent"}, subject)

      {:ok, export_raw, export_key} =
        ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject)

      assert String.starts_with?(agent_raw, "emk-")
      refute String.starts_with?(agent_raw, "emk-export-")
      assert String.starts_with?(export_raw, "emk-export-")

      # Both kinds authenticate through the one secret lookup.
      assert %ApiKey{kind: :audit_export} = ApiKeys.peek_api_key_by_secret(export_raw)

      # A rotation successor keeps its kind's prefix.
      assert {:ok, successor_raw, _successor} = ApiKeys.rotate_api_key(export_key, subject)
      assert String.starts_with?(successor_raw, "emk-export-")
    end

    test "returns raw + persisted key" do
      {_owner, account, subject} = owner_subject_pair()

      assert {:ok, raw, %ApiKey{} = key} =
               ApiKeys.create_key(
                 %{
                   name: "ci"
                 },
                 subject
               )

      assert String.starts_with?(raw, "emk-")
      assert key.account_id == account.id
      assert key.created_by_membership_id == subject.membership_id
      assert is_binary(key.key_hash)
      assert is_binary(key.key_prefix)
    end

    test "the create form's raw browser params mint a key with a UTC expiry" do
      {_owner, _account, subject} = owner_subject_pair()

      params = %{
        "name" => "expiring-bot",
        "description" => "laptop bridge",
        "expires_at" => "2099-12-25T10:30"
      }

      assert {:ok, _raw, %ApiKey{} = key} = ApiKeys.create_key(params, subject)

      assert key.name == "expiring-bot"
      assert key.description == "laptop bridge"
      assert key.expires_at == ~U[2099-12-25 10:30:00.000000Z]
    end

    test "blank browser values mean no description and the default expiry" do
      {_owner, _account, subject} = owner_subject_pair()
      params = %{"name" => "blank-bot", "description" => "   ", "expires_at" => ""}

      assert {:ok, _raw, %ApiKey{description: nil, expires_at: expires_at}} =
               ApiKeys.create_key(params, subject)

      expected = DateTime.add(DateTime.utc_now(), 365, :day)
      assert_in_delta DateTime.to_unix(expires_at), DateTime.to_unix(expected), 120
    end

    # A date the server can't read must come back to the operator, not fall
    # through to the one-year default as a key they didn't ask for.
    test "a malformed expiry is a field error — no key, no audit row" do
      {_owner, _account, subject} = owner_subject_pair()
      params = %{"name" => "bad-date", "expires_at" => "25/12/2030"}

      assert {:error, changeset} = ApiKeys.create_key(params, subject)
      assert "is invalid" in errors_on(changeset).expires_at

      refute Repo.one(ApiKey)

      assert {:ok, [], _meta} =
               Audit.list_events(subject, filter: [event_type: ["api_key.created"]])
    end

    test "an expiry at or before now is a field error — no key, no audit row" do
      {_owner, _account, subject} = owner_subject_pair()
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      assert {:error, changeset} = ApiKeys.create_key(%{name: "dead", expires_at: past}, subject)
      assert "must be in the future" in errors_on(changeset).expires_at

      refute Repo.one(ApiKey)

      assert {:ok, [], _meta} =
               Audit.list_events(subject, filter: [event_type: ["api_key.created"]])
    end

    test "an attrs-supplied account_id cannot mint into another account" do
      {_owner, account, subject} = owner_subject_pair()
      other_account = Fixtures.Accounts.create_account()
      attrs = %{"name" => "crafted", "account_id" => other_account.id}

      assert {:ok, _raw, %ApiKey{account_id: account_id}} = ApiKeys.create_key(attrs, subject)

      assert account_id == account.id
      assert [%ApiKey{account_id: ^account_id}] = Repo.all(ApiKey)
    end

    test "MCP keys default to a one-year expiry when none is given" do
      {_owner, _account, subject} = owner_subject_pair()

      assert {:ok, _raw, %ApiKey{expires_at: exp} = key} =
               ApiKeys.create_key(%{name: "mcp"}, subject)

      assert exp
      assert ApiKeys.key_usable?(key, DateTime.utc_now())

      expected = DateTime.add(DateTime.utc_now(), 365, :day)
      assert_in_delta DateTime.to_unix(exp), DateTime.to_unix(expected), 120
    end

    test "an explicit expiry is honoured, never overridden by the default" do
      {_owner, _account, subject} = owner_subject_pair()
      explicit = DateTime.add(DateTime.utc_now(), 3600, :second)

      assert {:ok, _raw, %ApiKey{expires_at: exp}} =
               ApiKeys.create_key(%{name: "short", expires_at: explicit}, subject)

      assert DateTime.to_unix(exp) == DateTime.to_unix(explicit)
    end

    test "audit-export tokens never get a default expiry — it would break log shipping" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      assert {:ok, _raw, %ApiKey{expires_at: nil}} =
               ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject)
    end

    test "a free account cannot mint an audit-export token — export is the paid surface" do
      {_owner, _account, subject} = owner_subject_pair()

      assert ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject) ==
               {:error, :audit_export_not_available}

      refute Repo.one(ApiKey)
    end

    test "a withdrawn entitlement blocks the mint even on Team" do
      {_owner, account, subject} = owner_subject_pair()

      Fixtures.Accounts.create_subscription(account, "team",
        entitlements: %{"features_audit_export_enabled?" => false}
      )

      assert ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject) ==
               {:error, :audit_export_not_available}
    end

    test "a canceled subscription cannot mint a continuous-export token" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team", status: "canceled")

      assert ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject) ==
               {:error, :audit_export_not_available}

      refute Repo.one(ApiKey)
    end

    test "a granted entitlement enables the mint on an otherwise ineligible plan" do
      {_owner, account, subject} = owner_subject_pair()

      Fixtures.Accounts.create_subscription(account, "starter-2027",
        entitlements: %{"features_audit_export_enabled?" => true}
      )

      assert {:ok, _raw, %ApiKey{kind: :audit_export}} =
               ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject)
    end

    test "an operator may mint an MCP key — the issue tier, same as a quick key" do
      account = Fixtures.Accounts.create_account()

      membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator"
        )

      subject = Fixtures.Subjects.subject_for(membership)

      assert {:ok, _raw, %ApiKey{kind: :mcp} = key} = ApiKeys.create_key(%{name: "ci"}, subject)

      assert key.created_by_membership_id == membership.id
    end

    test "the key binds to the MINTER's membership, never an attrs-supplied one" do
      # The scope invariant: a key resolves `created_by_membership`'s runner and
      # pack access at call time, so binding it to the minter is what stops a
      # key carrying more access than the member who minted it.
      account = Fixtures.Accounts.create_account()

      operator_membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator"
        )

      owner_membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "owner"
        )

      subject = Fixtures.Subjects.subject_for(operator_membership)
      attrs = %{"name" => "crafted", "created_by_membership_id" => owner_membership.id}

      assert {:ok, _raw, %ApiKey{} = key} = ApiKeys.create_key(attrs, subject)

      assert key.created_by_membership_id == operator_membership.id
    end

    test "an operator cannot mint an audit-export token even where the plan allows it" do
      # `:audit_export` is a different capability — the account's whole audit
      # stream, not this member's runner scope — so it keeps `manage_api_keys`.
      account = Fixtures.Accounts.create_account()
      Fixtures.Accounts.create_subscription(account, "team")

      membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator"
        )

      subject = Fixtures.Subjects.subject_for(membership)

      assert ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject) ==
               {:error, :unauthorized}

      refute Repo.one(ApiKey)
    end

    test "a viewer holds only view_api_keys and cannot mint at all" do
      account = Fixtures.Accounts.create_account()
      membership = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      subject = Fixtures.Subjects.subject_for(membership)

      assert ApiKeys.create_key(%{name: "peek"}, subject) == {:error, :unauthorized}
      refute Repo.one(ApiKey)
    end

    test "a stale admin subject cannot mint after its membership is demoted" do
      account = Fixtures.Accounts.create_account()
      Fixtures.Accounts.create_subscription(account, "team")
      admin_subject = member_subject(account, :admin)

      {:ok, membership} =
        Accounts.fetch_active_membership(Repo, account.id, admin_subject.membership_id)

      Fixtures.Memberships.force_role(membership, "viewer")

      assert ApiKeys.create_key(%{name: "late", kind: :audit_export}, admin_subject) ==
               {:error, :unauthorized}

      refute Repo.one(ApiKey)
    end

    test "a stale subject cannot create a key after the account is disabled" do
      {_owner, account, subject} = owner_subject_pair()

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      assert ApiKeys.create_key(%{name: "late"}, subject) == {:error, :not_found}
    end

    # Minting a SIEM export token writes an `api_key.created` audit row in the
    # SAME transaction (create_key's Multi.insert(:audit, …)), stamped with the
    # new key as target + its kind in the payload. The mint of a log-shipping
    # credential is itself part of the log it ships.
    test "minting an audit-export token writes an api_key.created audit row" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      assert {:ok, _raw, key} =
               ApiKeys.create_key(%{name: "SIEM export", kind: :audit_export}, subject)

      {:ok, events, _meta} =
        Audit.list_events(subject, filter: [event_type: ["api_key.created"]])

      assert [event] = Enum.filter(events, &(&1.target_id == key.id))
      assert event.target_kind == "api_key"
      assert event.target_label == "SIEM export"
      # Persisted payload is string-keyed (reloaded through JSON); the key kind
      # is recorded so an auditor sees what kind of credential was minted.
      assert event.payload["kind"] == "audit_export"
    end
  end

  describe "create_service_account_key/3" do
    test "mints an agent key that acts as the service account, with its reach" do
      {owner, account, subject} = owner_subject_pair()
      {:ok, scoped} = Accounts.RunnerAccess.restricted(["web"], [])

      service_account =
        Fixtures.Memberships.create_service_account(account_id: account.id, runner_access: scoped)

      ApiKeys.subscribe_account_api_keys(account.id)

      assert {:ok, raw, %ApiKey{} = key} =
               ApiKeys.create_service_account_key(service_account.id, %{name: "Ryker"}, subject)

      created_key_id = key.id
      assert_receive {:list_changed, :api_key, "api_key.created", ^created_key_id}

      assert key.kind == :mcp
      assert key.created_by_membership_id == service_account.id
      assert key.issued_by_membership_id == owner.id
      assert DateTime.after?(key.expires_at, DateTime.utc_now())

      key_id = key.id
      assert %ApiKey{id: ^key_id} = authenticated = ApiKeys.peek_api_key_by_secret(raw)

      mcp_subject = Subject.for_api_key(authenticated, account)
      assert Accounts.runner_access_for_subject(mcp_subject) == scoped

      owner_id = owner.id

      assert %Audit.Event{actor_id: ^owner_id, target_id: ^key_id} =
               Audit.Event.Query.all()
               |> Audit.Event.Query.by_account_id(account.id)
               |> Audit.Event.Query.by_event_type("api_key.created")
               |> Repo.one()
    end

    test "the key keeps working after the admin who minted it leaves" do
      account = Fixtures.Accounts.create_account()
      admin = Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)
      subject = Fixtures.Subjects.subject_for(admin)
      ApiKeys.subscribe_account_api_keys(account.id)

      {:ok, raw, key} =
        ApiKeys.create_service_account_key(service_account.id, %{name: "Ryker"}, subject)

      Fixtures.Memberships.mark_membership_as_deleted(admin)

      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(raw)

      key_id = key.id
      assert_receive {:list_changed, :api_key, "api_key.created", ^key_id}
    end

    test "the key stops working while its service account is suspended" do
      account = Fixtures.Accounts.create_account()
      owner = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)
      subject = Fixtures.Subjects.subject_for(owner)
      ApiKeys.subscribe_account_api_keys(account.id)

      {:ok, raw, key} =
        ApiKeys.create_service_account_key(service_account.id, %{name: "Ryker"}, subject)

      Fixtures.Memberships.suspend_membership(service_account)

      assert ApiKeys.peek_api_key_by_secret(raw) == nil

      key_id = key.id
      assert_receive {:list_changed, :api_key, "api_key.created", ^key_id}
    end

    test "an operator cannot mint one" do
      account = Fixtures.Accounts.create_account()
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)
      subject = member_subject(account, :operator)

      assert ApiKeys.create_service_account_key(service_account.id, %{name: "Ryker"}, subject) ==
               {:error, :unauthorized}

      refute Repo.one(ApiKey)
    end

    test "only the subject's own service accounts" do
      {owner, account, subject} = owner_subject_pair()
      elsewhere = Fixtures.Memberships.create_service_account()
      person = Fixtures.Memberships.create_membership(account_id: account.id)

      for id <- [elsewhere.id, person.id, owner.id, "not-a-uuid"] do
        assert ApiKeys.create_service_account_key(id, %{name: "Ryker"}, subject) ==
                 {:error, :not_found}
      end

      refute Repo.one(ApiKey)
    end

    test "a scoped admin cannot mint a key for a service account that reaches further" do
      account = Fixtures.Accounts.create_account()
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)
      {:ok, scoped} = Accounts.RunnerAccess.restricted(["web"], [])

      subject =
        Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
        |> Fixtures.Memberships.force_runner_access(scoped)
        |> Fixtures.Subjects.subject_for()

      assert ApiKeys.create_service_account_key(service_account.id, %{name: "Ryker"}, subject) ==
               {:error, :runner_access_exceeds_subject}
    end

    test "a service account gets agent keys only" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)
      attrs = %{name: "siem", kind: :audit_export}

      assert ApiKeys.create_service_account_key(service_account.id, attrs, subject) ==
               {:error, :unauthorized}
    end

    test "a blank name is a field error" do
      {_owner, account, subject} = owner_subject_pair()
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      assert {:error, changeset} =
               ApiKeys.create_service_account_key(service_account.id, %{"name" => ""}, subject)

      assert "can't be blank" in errors_on(changeset).name
    end
  end

  describe "rotate_api_key/2" do
    test "mints a successor inheriting name + kind; the old key stays usable (overlap)" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, _raw, original} = ApiKeys.create_key(%{name: "claude"}, subject)

      assert {:ok, new_raw, successor} = ApiKeys.rotate_api_key(original, subject)

      assert String.starts_with?(new_raw, "emk-")
      assert successor.id != original.id
      # Identity + kind carried forward, plus the rotation back-link.
      assert successor.name == original.name
      assert successor.kind == original.kind
      assert successor.replaces_id == original.id
      assert successor.credential_lineage_id == original.credential_lineage_id

      events = Enum.filter(Repo.all(Audit.Event), &(&1.event_type == "api_key.created"))
      original_event = Enum.find(events, &(&1.target_id == original.id))
      replacement_event = Enum.find(events, &(&1.target_id == successor.id))
      assert original_event.payload["replaces_id"] == nil
      refute Map.has_key?(original_event.payload, "replaces_prefix")
      assert replacement_event.account_id == original.account_id
      assert replacement_event.actor_id == subject.membership_id
      assert replacement_event.payload["replaces_id"] == original.id
      assert replacement_event.payload["replaces_prefix"] == original.key_prefix
      refute Jason.encode!(replacement_event.payload) =~ new_raw

      # The old key isn't revoked — it overlaps until the successor's first
      # use (or a manual revoke).
      {:ok, reloaded} = ApiKeys.fetch_api_key_by_id(original.id, subject)
      assert is_nil(reloaded.revoked_at)
      assert ApiKeys.key_usable?(reloaded, DateTime.utc_now())
    end

    test "a successor keeps the chosen expiry, and an expired key cannot be rotated back to life" do
      {_owner, _account, subject} = owner_subject_pair()
      chosen = DateTime.add(DateTime.utc_now(), 10, :day)
      {:ok, _raw, original} = ApiKeys.create_key(%{name: "claude", expires_at: chosen}, subject)

      assert {:ok, _raw, successor} = ApiKeys.rotate_api_key(original, subject)
      assert successor.expires_at == original.expires_at

      {:ok, _raw, minted} = ApiKeys.create_key(%{name: "lapsed"}, subject)
      expired = Fixtures.ApiKeys.backdate_api_key_expiry(minted)

      assert ApiKeys.rotate_api_key(expired, subject) == {:error, :expired}
      refute ApiKeys.key_facts(expired, DateTime.utc_now()).rotatable?
      assert Repo.aggregate(ApiKey, :count) == 3
    end

    test "an audit-export key rotates on an entitled plan" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject)

      assert {:ok, _new_raw, %ApiKey{kind: :audit_export}} =
               ApiKeys.rotate_api_key(key, subject)
    end

    test "an audit-export key cannot mint a successor after the entitlement is withdrawn" do
      # Rotation mints a fresh export credential, so it is a mint path too — a
      # downgraded account keeps its existing token but cannot extend the line.
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject)

      Fixtures.Accounts.create_subscription(account, "team",
        entitlements: %{"features_audit_export_enabled?" => false}
      )

      assert ApiKeys.rotate_api_key(key, subject) == {:error, :audit_export_not_available}
    end

    test "rotation authorizes the persisted kind after the plan expires" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject)

      Fixtures.Accounts.create_subscription(account, "team", status: "canceled")

      # Callers do not get to relabel an audit credential as an ordinary MCP
      # key and use that weaker entitlement gate to mint its successor.
      forged = %{key | kind: :mcp}

      assert ApiKeys.rotate_api_key(forged, subject) ==
               {:error, :audit_export_not_available}

      assert Repo.aggregate(ApiKey, :count) == 1
    end

    test "an operator rotates a key they minted themselves" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)

      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, operator_subject)

      assert {:ok, new_raw, successor} = ApiKeys.rotate_api_key(key, operator_subject)

      assert String.starts_with?(new_raw, "emk-")
      assert successor.replaces_id == key.id
      # The successor inherits the minting membership, so the chain stays theirs.
      assert successor.created_by_membership_id == operator_subject.membership_id
    end

    test "an operator is refused on a key a teammate minted" do
      {_owner, account, owner_subject} = owner_subject_pair()

      {:ok, _raw, key} =
        ApiKeys.create_key(%{name: "k"}, owner_subject)

      operator_subject = member_subject(account, :operator)

      assert ApiKeys.rotate_api_key(key, operator_subject) == {:error, :unauthorized}
    end

    test "a demoted viewer is refused on the key they minted as an operator" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "inherited"}, operator_subject)

      membership =
        Repo.reload!(operator_subject.actor)
        |> Fixtures.Memberships.force_role("viewer")

      # A viewer can never mint a key, so the only way to hold one is a
      # demotion — and the own-key path asks for exactly what minting asked for.
      viewer_subject = Fixtures.Subjects.subject_for(membership)

      assert ApiKeys.rotate_api_key(key, viewer_subject) == {:error, :unauthorized}
    end

    test "an audit-export token cannot be rotated by a minter who lost manage_api_keys" do
      {_owner, account, owner_subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      admin_subject = member_subject(account, :admin)

      {:ok, _raw, key} =
        ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, admin_subject)

      membership =
        Repo.reload!(admin_subject.actor)
        |> Fixtures.Memberships.force_role("operator")

      demoted_subject = Fixtures.Subjects.subject_for(membership)

      # Rotating mints a FRESH export credential and hands back its secret, so
      # owning the row must not buy back a capability the demotion took away.
      assert ApiKeys.rotate_api_key(key, admin_subject) == {:error, :unauthorized}
      assert ApiKeys.rotate_api_key(key, demoted_subject) == {:error, :unauthorized}
      assert ApiKeys.rotate_api_key(key, owner_subject) == {:error, :unauthorized}
    end

    test "an owner can rotate an active admin's audit-export token" do
      {_owner, account, owner_subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      admin_subject = member_subject(account, :admin)

      {:ok, _raw, key} =
        ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, admin_subject)

      assert {:ok, _raw, %ApiKey{kind: :audit_export}} =
               ApiKeys.rotate_api_key(key, owner_subject)
    end

    test "a membership in another account cannot rotate the key its holder minted here" do
      account_one = Fixtures.Accounts.create_account()
      account_two = Fixtures.Accounts.create_account()

      membership_one =
        Fixtures.Memberships.create_membership(
          account_id: account_one.id,
          role: "operator"
        )

      membership_two =
        Fixtures.Memberships.create_membership(
          account_id: account_two.id,
          email: membership_one.email,
          role: "operator"
        )

      subject_one = Fixtures.Subjects.subject_for(membership_one)
      subject_two = Fixtures.Subjects.subject_for(membership_two)

      {:ok, _raw, key} = ApiKeys.create_key(%{name: "one"}, subject_one)

      # Ownership is the MINTING MEMBERSHIP, not the person: the same human in
      # another workspace is another member there.
      assert ApiKeys.rotate_api_key(key, subject_two) == {:error, :unauthorized}
    end

    test "an MCP subject cannot rotate the key it authenticates as" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, operator_subject)

      key_subject = Subject.for_api_key(key, account)

      # The MCP boundary's subject carries the key's OWN minting membership, so
      # ownership alone would match — a leaked secret must not be able to extend
      # its own life. The bridge's rotation path is the possession-authorized
      # install_auto_rotation_successor/3, not this one.
      assert key_subject.membership_id == operator_subject.membership_id
      assert ApiKeys.rotate_api_key(key, key_subject) == {:error, :unauthorized}
    end

    test "a revoked key cannot mint a late successor" do
      {_owner, _account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "revoked"}, subject)

      assert {:ok, %ApiKey{}} = ApiKeys.revoke_api_key(key, subject)
      assert ApiKeys.rotate_api_key(key, subject) == {:error, :revoked}
    end

    test "an OAuth backing key cannot be manually rotated" do
      # The agents UI hides Rotate for OAuth rows; this proves a crafted event
      # can't get through either — a fresh emk- secret can't reach the OAuth
      # client, so a successor would only break the connection.
      {owner, account, subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, backing} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      assert ApiKeys.rotate_api_key(backing, subject) == {:error, :oauth_backing}
    end

    test "a stale subject cannot rotate a key after the account is disabled" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "paused"}, subject)

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      assert ApiKeys.rotate_api_key(key, subject) == {:error, :unauthorized}
    end

    test "an owner of account B cannot rotate account A's key (cross-account → :not_found)" do
      {_owner_a, _account_a, subject_a} = owner_subject_pair()

      {:ok, _raw, key_a} =
        ApiKeys.create_key(%{name: "a"}, subject_a)

      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert ApiKeys.rotate_api_key(key_a, subject_b) == {:error, :not_found}
    end

    test "a scoped admin can't rotate a key that reaches further than them" do
      account = Fixtures.Accounts.create_account()
      owner = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")
      {_raw, key} = Fixtures.ApiKeys.create_api_key(created_by_membership_id: owner.id)
      {:ok, scoped} = Accounts.RunnerAccess.restricted(["web"], [])

      admin =
        Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")
        |> Fixtures.Memberships.force_runner_access(scoped)
        |> Fixtures.Subjects.subject_for()

      assert ApiKeys.rotate_api_key(key, admin) == {:error, :runner_access_exceeds_subject}
      assert Repo.reload!(key).rotated_to_id == nil
    end

    test "a successor names who rotated it when that is not its owner" do
      {owner, account, owner_subject} = owner_subject_pair()
      operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      {_raw, operator_key} =
        Fixtures.ApiKeys.create_api_key(created_by_membership_id: operator.id)

      {_raw, own_key} = Fixtures.ApiKeys.create_api_key(created_by_membership_id: owner.id)
      ApiKeys.subscribe_account_api_keys(account.id)

      assert {:ok, _raw, successor} = ApiKeys.rotate_api_key(operator_key, owner_subject)
      assert successor.issued_by_membership_id == owner_subject.membership_id

      assert {:ok, _raw, own_successor} = ApiKeys.rotate_api_key(own_key, owner_subject)
      assert own_successor.issued_by_membership_id == nil

      successor_id = successor.id
      own_successor_id = own_successor.id
      assert_receive {:list_changed, :api_key, "api_key.created", ^successor_id}
      assert_receive {:list_changed, :api_key, "api_key.created", ^own_successor_id}
    end
  end

  describe "install_auto_rotation_successor/3" do
    test "installs the exact client proposal once and acknowledges an idempotent retry" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, subject)
      key = Fixtures.ApiKeys.make_secret_due(key)
      key_subject = Subject.for_api_key(key, account)
      {successor_raw, prefix, hash} = Crypto.mint("emk-", 12)

      assert {:ok, successor} =
               ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject)

      assert successor.name == key.name
      assert successor.kind == :mcp
      assert successor.created_by_membership_id == key.created_by_membership_id
      assert successor.replaces_id == key.id
      assert successor.credential_lineage_id == key.credential_lineage_id
      assert successor.key_prefix == prefix
      assert Crypto.secure_compare(successor.key_hash, hash)
      # A new secret, never a new end date.
      assert successor.expires_at == key.expires_at

      {:ok, reloaded} = ApiKeys.fetch_api_key_by_id(key.id, subject)
      assert reloaded.rotated_to_id == successor.id
      assert is_nil(reloaded.revoked_at)

      assert {:ok, retried} =
               ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject)

      assert retried.id == successor.id
      assert length(Repo.all(ApiKey)) == 2

      rotations = Enum.filter(Repo.all(Audit.Event), &(&1.event_type == "api_key.auto_rotated"))
      assert [rotation] = rotations

      assert rotation.target_id == key.id
      assert rotation.payload["successor_prefix"] == successor.key_prefix

      assert %ApiKey{id: successor_id} = ApiKeys.peek_api_key_by_secret(successor_raw)
      assert successor_id == successor.id
    end

    for invalidation <- [:revoked, :deleted, :expired] do
      test "a lost acknowledgement does not promote a #{invalidation} successor" do
        {_owner, account, subject} = owner_subject_pair()
        {:ok, raw, key} = ApiKeys.create_key(%{name: "bridge"}, subject)
        key_subject = Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(key), account)
        {_raw, prefix, hash} = Crypto.mint("emk-", 12)
        {:ok, successor} = ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject)

        case unquote(invalidation) do
          :revoked -> assert {:ok, _} = ApiKeys.revoke_api_key(successor, subject)
          :deleted -> Fixtures.ApiKeys.mark_deleted(successor)
          :expired -> Fixtures.ApiKeys.backdate_api_key_expiry(successor)
        end

        assert {:error, :already_rotated} =
                 ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject)

        assert %ApiKey{id: id} = ApiKeys.peek_api_key_by_secret(raw)
        assert id == key.id
      end
    end

    test "a fresh secret is refused without opening the locking transaction, even near expiry" do
      # The bridge re-offers its proposal on every request; a secret younger
      # than the rotation interval must not lock the account row each time. A
      # near expiry is no reason to rotate: the successor would keep it.
      {_owner, account, subject} = owner_subject_pair()
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "steady", expires_at: soon}, subject)
      key_subject = Subject.for_api_key(key, account)
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      handler = "rotation-precheck-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:emisar, :repo, :query], &__MODULE__.repo_query/4, self())

      on_exit(fn -> :telemetry.detach(handler) end)

      assert ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject) ==
               {:error, :not_eligible}

      refute_received :repo_query
      assert Repo.aggregate(ApiKey, :count) == 1
    end

    test "a stale key subject cannot install a successor after the account is disabled" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "paused"}, subject)
      key_subject = Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(key), account)
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      assert ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject) ==
               {:error, :not_found}
    end

    test "a key cannot auto-rotate after its originating membership is demoted" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "stale"}, operator_subject)

      {:ok, membership} =
        Accounts.fetch_active_membership(Repo, account.id, operator_subject.membership_id)

      Fixtures.Memberships.force_role(membership, "viewer")
      key_subject = Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(key), account)
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      assert ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject) ==
               {:error, :not_eligible}

      assert Repo.aggregate(ApiKey, :count) == 1
    end

    test "a different proposal cannot replace an already-installed successor" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, subject)
      key_subject = Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(key), account)
      {_raw_one, prefix_one, hash_one} = Crypto.mint("emk-", 12)
      {_raw_two, prefix_two, hash_two} = Crypto.mint("emk-", 12)

      assert {:ok, _successor} =
               ApiKeys.install_auto_rotation_successor(prefix_one, hash_one, key_subject)

      assert ApiKeys.install_auto_rotation_successor(prefix_two, hash_two, key_subject) ==
               {:error, :already_rotated}
    end

    test "concurrent retries converge on one installed successor" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, subject)
      key_subject = Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(key), account)
      {_successor_raw, prefix, hash} = Crypto.mint("emk-", 12)

      results =
        1..8
        |> Enum.map(fn _ ->
          Task.async(fn ->
            ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject)
          end)
        end)
        |> Enum.map(&Task.await(&1, 5_000))

      assert Enum.all?(results, &match?({:ok, %ApiKey{}}, &1))

      assert results
             |> Enum.map(fn {:ok, successor} -> successor.id end)
             |> Enum.uniq()
             |> length() == 1

      assert length(Repo.all(ApiKey)) == 2
    end

    test "a quick key and a key with a fresh secret are not eligible" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      {:ok, _raw, quick} = ApiKeys.mint_quick_key(subject)
      {:ok, _raw, far_key} = ApiKeys.create_key(%{name: "far"}, subject)

      assert ApiKeys.install_auto_rotation_successor(
               prefix,
               hash,
               Subject.for_api_key(quick, account)
             ) == {:error, :not_eligible}

      assert ApiKeys.install_auto_rotation_successor(
               prefix,
               hash,
               Subject.for_api_key(far_key, account)
             ) == {:error, :not_eligible}
    end

    test "a revoked or expired key and an audit-export token are not eligible" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      {:ok, _raw, key} =
        ApiKeys.create_key(%{name: "r", expires_at: soon}, subject)

      {:ok, revoked} = ApiKeys.revoke_api_key(key, subject)
      revoked = Fixtures.ApiKeys.make_secret_due(revoked)

      {:ok, _raw, minted} = ApiKeys.create_key(%{name: "expired", expires_at: soon}, subject)

      expired =
        minted
        |> Fixtures.ApiKeys.make_secret_due()
        |> Fixtures.ApiKeys.backdate_api_key_expiry()

      {:ok, _raw, export} =
        ApiKeys.create_key(%{name: "siem", kind: :audit_export, expires_at: soon}, subject)

      export = Fixtures.ApiKeys.make_secret_due(export)

      assert ApiKeys.install_auto_rotation_successor(
               prefix,
               hash,
               Subject.for_api_key(revoked, account)
             ) == {:error, :not_eligible}

      assert ApiKeys.install_auto_rotation_successor(
               prefix,
               hash,
               Subject.for_api_key(expired, account)
             ) == {:error, :not_eligible}

      assert ApiKeys.install_auto_rotation_successor(
               prefix,
               hash,
               Subject.for_api_key(export, account)
             ) == {:error, :not_eligible}
    end

    test "invalid material and a user subject are refused" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "expiring", expires_at: soon}, subject)

      assert ApiKeys.install_auto_rotation_successor(prefix, hash, subject) ==
               {:error, :not_eligible}

      assert ApiKeys.install_auto_rotation_successor(
               "emk-short",
               hash,
               Subject.for_api_key(key, account)
             ) == {:error, :invalid_successor}

      assert ApiKeys.install_auto_rotation_successor(
               <<"emk-", 0xFF, "abcdefg">>,
               hash,
               Subject.for_api_key(key, account)
             ) == {:error, :invalid_successor}
    end

    test "an API key cannot install a successor in another account" do
      {_owner_a, _account_a, subject_a} = owner_subject_pair()
      # Due for rotation, so the account scope is what refuses it.
      {:ok, _raw, key_a} = ApiKeys.create_key(%{name: "a"}, subject_a)
      key_a = Fixtures.ApiKeys.make_secret_due(key_a)
      {_owner_b, account_b, _subject_b} = owner_subject_pair()
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)
      forged_subject = Subject.for_api_key(key_a, account_b)

      assert ApiKeys.install_auto_rotation_successor(prefix, hash, forged_subject) ==
               {:error, :not_found}
    end

    test "an old connection keeps rotating, and every successor keeps the chosen expiry" do
      {_owner, account, subject} = owner_subject_pair()
      chosen = DateTime.add(DateTime.utc_now(), 200, :day)
      {:ok, _raw, origin} = ApiKeys.create_key(%{name: "aged", expires_at: chosen}, subject)

      origin =
        Fixtures.ApiKeys.backdate_api_key_inserted_at(
          origin,
          DateTime.add(DateTime.utc_now(), -120, :day)
        )

      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      assert {:ok, successor} =
               ApiKeys.install_auto_rotation_successor(
                 prefix,
                 hash,
                 Subject.for_api_key(origin, account)
               )

      successor = Fixtures.ApiKeys.make_secret_due(successor)
      {_raw, next_prefix, next_hash} = Crypto.mint("emk-", 12)

      assert {:ok, next} =
               ApiKeys.install_auto_rotation_successor(
                 next_prefix,
                 next_hash,
                 Subject.for_api_key(successor, account)
               )

      assert successor.expires_at == origin.expires_at
      assert next.expires_at == origin.expires_at
      assert next.credential_lineage_id == origin.credential_lineage_id
    end

    test "a successor inherits the expiry warning, so rotation never repeats it" do
      {_owner, account, subject} = owner_subject_pair()
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "warned", expires_at: soon}, subject)
      assert {:ok, warned} = ApiKeys.mark_expiry_notice_sent(key)
      {_raw, prefix, hash} = Crypto.mint("emk-", 12)

      assert {:ok, successor} =
               ApiKeys.install_auto_rotation_successor(
                 prefix,
                 hash,
                 Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(warned), account)
               )

      assert successor.expiry_notice_sent_at == warned.expiry_notice_sent_at
      assert ApiKeys.list_keys_due_for_expiry_notice(DateTime.utc_now()) == []
    end

    test "a service account key's successor keeps who issued it" do
      account = Fixtures.Accounts.create_account()
      owner = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          created_by_membership_id: service_account.id,
          issued_by_membership_id: owner.id
        )

      {_raw, prefix, hash} = Crypto.mint("emk-", 12)
      key_subject = Subject.for_api_key(Fixtures.ApiKeys.make_secret_due(key), account)
      ApiKeys.subscribe_account_api_keys(account.id)

      assert {:ok, successor} =
               ApiKeys.install_auto_rotation_successor(prefix, hash, key_subject)

      assert successor.created_by_membership_id == service_account.id
      assert successor.issued_by_membership_id == owner.id

      successor_id = successor.id
      assert_receive {:list_changed, :api_key, "api_key.created", ^successor_id}
    end
  end

  describe "subscribe_account_api_keys/1" do
    test "the subscriber receives the account's api-key list broadcasts" do
      {_owner, account, subject} = owner_subject_pair()

      assert ApiKeys.subscribe_account_api_keys(account.id) == :ok

      # Minting a key publishes `api_key.created` on the topic just joined.
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "agent"}, subject)

      assert_receive {:list_changed, :api_key, "api_key.created", key_id}
      assert key_id == key.id
    end

    test "a subscriber to account A does not receive account B's broadcasts" do
      {_owner_a, account_a, _subject_a} = owner_subject_pair()
      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert ApiKeys.subscribe_account_api_keys(account_a.id) == :ok

      # The mint happens on B's topic — A's subscriber must hear nothing.
      {:ok, _raw, _key} =
        ApiKeys.create_key(%{name: "b-agent"}, subject_b)

      refute_receive {:list_changed, :api_key, _event, _key_id}
    end
  end

  describe "broadcast_backing_key_created/1" do
    test "announces the consent-minted key on the account topic" do
      {owner, account, _subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, key} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      :ok = ApiKeys.subscribe_account_api_keys(account.id)
      assert ApiKeys.broadcast_backing_key_created(key) == :ok

      assert_receive {:list_changed, :api_key, "api_key.created", key_id}
      assert key_id == key.id
    end
  end

  describe "broadcast_backing_key_revoked/1" do
    test "announces an OAuth backing-key revocation on the account topic" do
      {owner, account, _subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, key} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      :ok = ApiKeys.subscribe_account_api_keys(account.id)
      assert ApiKeys.broadcast_backing_key_revoked(key) == :ok

      assert_receive {:list_changed, :api_key, "api_key.revoked", key_id}
      assert key_id == key.id
    end
  end

  describe "mint_quick_key/2" do
    test "mints a pre-scoped auto key, hidden until first use" do
      {_owner, _account, subject} = owner_subject_pair()

      assert {:ok, raw, %ApiKey{} = key} = ApiKeys.mint_quick_key(subject)
      assert String.starts_with?(raw, "emk-")
      assert %DateTime{} = key.auto_generated_at
      assert key.kind == :mcp

      # Quick keys carry the same one-year default expiry as custom MCP keys.
      expected = DateTime.add(DateTime.utc_now(), 365, :day)
      assert_in_delta DateTime.to_unix(key.expires_at), DateTime.to_unix(expected), 120

      # Auto-unused keys never show on the operator-facing list.
      assert {:ok, [], _} = ApiKeys.list_api_keys_for_account(subject)
    end

    test "refuses to mint into a disabled account" do
      {_owner, account, subject} = owner_subject_pair()

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      assert ApiKeys.mint_quick_key(subject) == {:error, :not_found}
      refute Repo.one(ApiKey)
    end

    test "refuses a held session whose grant ended before the mint took the lock" do
      {_owner, _account, subject} = owner_subject_pair()
      member = Repo.get!(Accounts.Membership, subject.membership_id)
      assert {:ok, %{count: 1}} = Emisar.Auth.delete_membership_sessions(member, Repo)

      assert ApiKeys.mint_quick_key(subject) == {:error, :unauthorized}
      refute Repo.one(ApiKey)
    end

    test "ring eviction drops the oldest auto-unused key past the cap, never a used one" do
      {_owner, _account, subject} = owner_subject_pair()
      Emisar.Config.put_override(:emisar, :api_key_quick_ring_cap, 1)
      Emisar.Config.put_override(:emisar, :api_key_quick_eviction_grace_seconds, 0)

      {:ok, used_raw, used_key} = ApiKeys.mint_quick_key(subject)
      # First use clears the auto flag — eviction must not touch it.
      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(used_raw)

      {:ok, _raw, evictable} = ApiKeys.mint_quick_key(subject)
      {:ok, _raw, survivor} = ApiKeys.mint_quick_key(subject)

      refute Repo.reload(evictable)
      assert Repo.reload(survivor)
      assert Repo.reload(used_key)
    end

    test "rotated_to_id carries a covering index so the eviction DELETE never seq-scans" do
      # Index existence has no domain-observable behavior (the DELETE above
      # succeeds either way), so §7's catalog-inspection carve-out applies:
      # this is the only assertion that proves the FK's covering index exists.
      %{rows: [[count]]} =
        Ecto.Adapters.SQL.query!(
          Repo,
          "SELECT count(*) FROM pg_indexes WHERE tablename = 'api_keys' AND indexname = 'api_keys_rotated_to_id_index'",
          []
        )

      assert count == 1
    end

    test "a viewer (no issue_quick_key permission) is refused with :unauthorized" do
      # Operators CAN mint the quick key; only viewers are below the
      # `issue_quick` line, so the denial subject must be a viewer.
      account = Fixtures.Accounts.create_account()
      viewer = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      subject = Fixtures.Subjects.subject_for(viewer)

      assert ApiKeys.mint_quick_key(subject) == {:error, :unauthorized}
    end

    test "a stale operator subject cannot mint after its membership is demoted" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)

      {:ok, membership} =
        Accounts.fetch_active_membership(Repo, account.id, operator_subject.membership_id)

      Fixtures.Memberships.force_role(membership, "viewer")

      assert ApiKeys.mint_quick_key(operator_subject) == {:error, :unauthorized}
      refute Repo.one(ApiKey)
    end
  end

  describe "revoke_api_key/2" do
    test "marks revoked_at" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      assert {:ok, %ApiKey{revoked_at: %DateTime{}, revoked_by_membership_id: id}} =
               ApiKeys.revoke_api_key(key, subject)

      assert id == subject.membership_id
      assert Repo.reload!(key).revoked_at
    end

    test "revokes every pending rotation descendant without touching unrelated keys" do
      {owner, account, subject} = owner_subject_pair()
      {:ok, source_raw, source} = ApiKeys.create_key(%{name: "source"}, subject)
      source = Fixtures.ApiKeys.make_secret_due(source)
      {pending_raw, prefix, hash} = Crypto.mint("emk-", 12)

      assert {:ok, pending} =
               ApiKeys.install_auto_rotation_successor(
                 prefix,
                 hash,
                 Subject.for_api_key(source, account)
               )

      # The forward link alone still declares the pending successor. A partial
      # back-link must not let that credential escape an explicit revocation.
      pending = pending |> Ecto.Changeset.change(replaces_id: nil) |> Repo.update!()

      assert {:ok, leaf_raw, leaf} = ApiKeys.rotate_api_key(pending, subject)

      {branch_raw, branch} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: owner.id
        )

      branch = Fixtures.ApiKeys.force_replaces(branch, source.id)
      assert {:ok, unrelated_raw, unrelated} = ApiKeys.create_key(%{name: "unrelated"}, subject)

      assert {:ok, %ApiKey{id: source_id}} = ApiKeys.revoke_api_key(source, subject)
      assert source_id == source.id

      for key <- [source, pending, leaf, branch] do
        revoked = Repo.reload!(key)
        assert %DateTime{} = revoked.revoked_at
        assert revoked.revoked_by_membership_id == subject.membership_id
      end

      for raw <- [source_raw, pending_raw, leaf_raw, branch_raw] do
        refute ApiKeys.peek_api_key_by_secret(raw)
      end

      assert %ApiKey{id: unrelated_id} = ApiKeys.peek_api_key_by_secret(unrelated_raw)
      assert unrelated_id == unrelated.id
      assert is_nil(Repo.reload!(unrelated).revoked_at)

      {:ok, events, _meta} =
        Audit.list_events(subject, filter: [event_type: ["api_key.revoked"]])

      events_by_target = Map.new(events, &{&1.target_id, &1})

      assert Map.keys(events_by_target) |> MapSet.new() ==
               MapSet.new([source.id, pending.id, leaf.id, branch.id])

      refute Map.has_key?(events_by_target[source.id].payload, "cascade_source_id")

      for key <- [pending, leaf, branch] do
        assert events_by_target[key.id].payload["cascade_source_id"] == source.id
      end
    end

    test "an operator revokes a key they minted themselves" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, operator_subject)

      assert {:ok, %ApiKey{revoked_at: %DateTime{}, revoked_by_membership_id: revoked_by_id}} =
               ApiKeys.revoke_api_key(key, operator_subject)

      assert revoked_by_id == operator_subject.membership_id
      assert Repo.reload!(key).revoked_at
    end

    test "an operator is refused on a key a teammate minted" do
      account = Fixtures.Accounts.create_account()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      operator_subject = member_subject(account, :operator)

      assert ApiKeys.revoke_api_key(key, operator_subject) == {:error, :unauthorized}
      refute Repo.reload!(key).revoked_at
    end

    test "a demoted viewer is refused on the key they minted as an operator" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "inherited"}, operator_subject)

      membership =
        Repo.reload!(operator_subject.actor)
        |> Fixtures.Memberships.force_role("viewer")

      viewer_subject = Fixtures.Subjects.subject_for(membership)

      assert ApiKeys.revoke_api_key(key, viewer_subject) == {:error, :unauthorized}
      refute Repo.reload!(key).revoked_at
    end

    test "a membership in another account cannot revoke the key its holder minted here" do
      account_one = Fixtures.Accounts.create_account()
      account_two = Fixtures.Accounts.create_account()

      membership_one =
        Fixtures.Memberships.create_membership(
          account_id: account_one.id,
          role: "operator"
        )

      membership_two =
        Fixtures.Memberships.create_membership(
          account_id: account_two.id,
          email: membership_one.email,
          role: "operator"
        )

      subject_one = Fixtures.Subjects.subject_for(membership_one)
      subject_two = Fixtures.Subjects.subject_for(membership_two)

      {:ok, _raw, key} = ApiKeys.create_key(%{name: "one"}, subject_one)

      assert ApiKeys.revoke_api_key(key, subject_two) == {:error, :unauthorized}
      refute Repo.reload!(key).revoked_at
    end

    test "an MCP subject cannot revoke the key it authenticates as" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "claude"}, operator_subject)

      assert ApiKeys.revoke_api_key(key, Subject.for_api_key(key, account)) ==
               {:error, :unauthorized}

      refute Repo.reload!(key).revoked_at
    end

    test "an owner of account B cannot revoke account A's key (cross-account → :not_found)" do
      account_a = Fixtures.Accounts.create_account()
      {_raw, key_a} = Fixtures.ApiKeys.create_api_key(account_id: account_a.id)

      {_owner_b, _account_b, subject_b} = owner_subject_pair()

      assert ApiKeys.revoke_api_key(key_a, subject_b) == {:error, :not_found}
      refute Repo.reload!(key_a).revoked_at
    end

    test "a different admin retrying a stale key preserves the original revocation receipt" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      :ok = ApiKeys.subscribe_account_api_keys(account.id)
      id = key.id

      assert {:ok, %ApiKey{revoked_at: %DateTime{} = first}} =
               ApiKeys.revoke_api_key(key, subject)

      assert_receive {:list_changed, :api_key, "api_key.revoked", ^id}
      other_admin = member_subject(account, :admin)

      assert {:ok, %ApiKey{revoked_at: %DateTime{} = second} = again} =
               ApiKeys.revoke_api_key(key, other_admin)

      assert second == first
      assert again.revoked_by_membership_id == subject.membership_id
      assert Repo.reload!(key).revoked_at
      refute_receive {:list_changed, :api_key, "api_key.revoked", ^id}

      assert {:ok, [event], _meta} =
               Audit.list_events(subject, filter: [event_type: ["api_key.revoked"]])

      assert event.target_id == id
    end

    test "revoking a rotation-retired ancestor still contains its live successor" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, source} = ApiKeys.create_key(%{name: "Source"}, subject)
      {:ok, raw, successor} = ApiKeys.rotate_api_key(source, subject)
      assert ApiKeys.peek_api_key_by_secret(raw)
      retired = Repo.reload!(source)
      assert %DateTime{} = retired.revoked_at
      assert is_nil(retired.revoked_by_membership_id)
      :ok = ApiKeys.subscribe_account_api_keys(account.id)

      assert {:ok, revoked} = ApiKeys.revoke_api_key(source, subject)
      assert revoked.revoked_at == retired.revoked_at
      assert is_nil(revoked.revoked_by_membership_id)
      assert Repo.reload!(successor).revoked_by_membership_id == subject.membership_id
      refute ApiKeys.peek_api_key_by_secret(raw)
      source_id = source.id
      successor_id = successor.id
      assert_receive {:list_changed, :api_key, "api_key.revoked", ^successor_id}
      refute_receive {:list_changed, :api_key, "api_key.revoked", ^source_id}

      assert {:ok, [event], _meta} =
               Audit.list_events(subject, filter: [event_type: ["api_key.revoked"]])

      assert event.target_id == successor.id
      assert event.payload["cascade_source_id"] == source.id
    end
  end

  describe "revoke_all_api_keys_for_member/2" do
    test "revokes every usable mcp key the member owns, chains included, with per-key audit" do
      {_owner, account, subject} = owner_subject_pair()
      operator_subject = member_subject(account, :operator)
      membership_id = operator_subject.membership_id

      {:ok, laptop_raw, laptop_key} = ApiKeys.create_key(%{name: "laptop"}, operator_subject)
      {:ok, desktop_raw, desktop_key} = ApiKeys.create_key(%{name: "desktop"}, operator_subject)
      {:ok, successor_raw, successor} = ApiKeys.rotate_api_key(laptop_key, operator_subject)

      assert ApiKeys.revoke_all_api_keys_for_member(membership_id, subject) == {:ok, 3}

      for key <- [laptop_key, desktop_key, successor] do
        revoked = Repo.reload!(key)
        assert %DateTime{} = revoked.revoked_at
        assert revoked.revoked_by_membership_id == subject.membership_id
      end

      for raw <- [laptop_raw, desktop_raw, successor_raw] do
        refute ApiKeys.peek_api_key_by_secret(raw)
      end

      {:ok, events, _meta} =
        Audit.list_events(subject, filter: [event_type: ["api_key.revoked"]])

      assert events |> Enum.map(& &1.target_id) |> MapSet.new() ==
               MapSet.new([laptop_key.id, desktop_key.id, successor.id])
    end

    test "leaves other members' keys, audit-export tokens, and revoked keys alone" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      operator_subject = member_subject(account, :operator)
      membership_id = operator_subject.membership_id

      {:ok, _active_raw, active_key} = ApiKeys.create_key(%{name: "active"}, operator_subject)
      {:ok, _stale_raw, stale_key} = ApiKeys.create_key(%{name: "stale"}, operator_subject)
      {:ok, _} = ApiKeys.revoke_api_key(stale_key, operator_subject)
      stale_revoked_at = Repo.reload!(stale_key).revoked_at

      {:ok, _export_raw, export_key} =
        ApiKeys.create_key(%{name: "siem", kind: :audit_export}, subject)

      {:ok, _other_raw, other_key} = ApiKeys.create_key(%{name: "teammate"}, subject)

      assert ApiKeys.revoke_all_api_keys_for_member(membership_id, subject) == {:ok, 1}

      assert %DateTime{} = Repo.reload!(active_key).revoked_at
      assert Repo.reload!(stale_key).revoked_at == stale_revoked_at
      assert is_nil(Repo.reload!(export_key).revoked_at)
      assert is_nil(Repo.reload!(other_key).revoked_at)
    end

    test "an operator revokes all of their own keys" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)

      {:ok, _raw_one, key_one} = ApiKeys.create_key(%{name: "laptop"}, operator_subject)
      {:ok, _raw_two, key_two} = ApiKeys.create_key(%{name: "phone"}, operator_subject)

      assert ApiKeys.revoke_all_api_keys_for_member(
               operator_subject.membership_id,
               operator_subject
             ) == {:ok, 2}

      assert %DateTime{} = Repo.reload!(key_one).revoked_at
      assert %DateTime{} = Repo.reload!(key_two).revoked_at
    end

    test "an operator is refused on another member's keys" do
      account = Fixtures.Accounts.create_account()
      target_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "target"}, target_subject)
      operator_subject = member_subject(account, :operator)

      assert ApiKeys.revoke_all_api_keys_for_member(
               target_subject.membership_id,
               operator_subject
             ) == {:error, :unauthorized}

      assert is_nil(Repo.reload!(key).revoked_at)
    end

    test "a manager passing another account's membership revokes nothing" do
      {_owner, _account, subject} = owner_subject_pair()
      other_account = Fixtures.Accounts.create_account()
      other_subject = member_subject(other_account, :operator)
      {:ok, _raw, other_key} = ApiKeys.create_key(%{name: "elsewhere"}, other_subject)

      assert ApiKeys.revoke_all_api_keys_for_member(other_subject.membership_id, subject) ==
               {:ok, 0}

      assert is_nil(Repo.reload!(other_key).revoked_at)
    end
  end

  describe "revoke_credentials_for_membership/2" do
    test "revokes that membership's active keys only, idempotently" do
      account = Fixtures.Accounts.create_account()
      membership = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

      {_r1, key1} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: membership.id
        )

      {_r2, key2} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: membership.id
        )

      # A key minted by a different member must be left alone.
      other = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

      {_r3, other_key} =
        Fixtures.ApiKeys.create_api_key(
          account_id: account.id,
          created_by_membership_id: other.id
        )

      assert ApiKeys.revoke_credentials_for_membership(Repo, membership.id) ===
               {:ok, %{api_keys: 2, device_grants: 0}}

      refute is_nil(Repo.reload!(key1).revoked_at)
      refute is_nil(Repo.reload!(key2).revoked_at)
      assert is_nil(Repo.reload!(other_key).revoked_at)

      # Already-revoked keys aren't re-counted.
      assert ApiKeys.revoke_credentials_for_membership(Repo, membership.id) ===
               {:ok, %{api_keys: 0, device_grants: 0}}
    end

    test "denies only that membership's live approved grants, idempotently" do
      {_owner, account, subject} = owner_subject_pair()
      other_subject = member_subject(account, :operator)

      {:ok, _device_code, _target_user_code, target_grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, target} = ApiKeys.approve_device_grant(target_grant, subject)

      {:ok, _device_code, _other_user_code, other_grant} =
        ApiKeys.open_device_grant(["cursor"], %RequestContext{})

      {:ok, other} = ApiKeys.approve_device_grant(other_grant, other_subject)

      assert ApiKeys.revoke_credentials_for_membership(Repo, subject.membership_id) ==
               {:ok, %{api_keys: 0, device_grants: 1}}

      assert Repo.reload!(target).status == :denied
      assert Repo.reload!(other).status == :approved

      assert ApiKeys.revoke_credentials_for_membership(Repo, subject.membership_id) ==
               {:ok, %{api_keys: 0, device_grants: 0}}
    end

    test "joins the caller's transaction so a later failure restores every credential" do
      {_owner, _account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "agent"}, subject)

      {:ok, _device_code, _user_code, pending_grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, grant} = ApiKeys.approve_device_grant(pending_grant, subject)

      result =
        Multi.new()
        |> Multi.run(:credentials, fn repo, _changes ->
          ApiKeys.revoke_credentials_for_membership(repo, subject.membership_id)
        end)
        |> Multi.run(:forced_failure, fn _repo, _changes -> {:error, :forced_rollback} end)
        |> Repo.commit_multi()

      assert result == {:error, :forced_rollback}
      assert is_nil(Repo.reload!(key).revoked_at)
      assert Repo.reload!(grant).status == :approved
    end
  end

  describe "peek_api_key_by_secret/1" do
    test "returns nil for a malformed-UTF-8 secret without querying it" do
      assert ApiKeys.peek_api_key_by_secret("emk-" <> :binary.copy(<<0xFF>>, 40)) == nil
    end

    test "returns the key for a valid raw secret + bumps last_used_at" do
      {raw, key} = Fixtures.ApiKeys.create_api_key()
      refute key.last_used_at

      assert %ApiKey{id: id, last_used_at: ts} = ApiKeys.peek_api_key_by_secret(raw)
      assert id == key.id
      assert %DateTime{} = ts
    end

    test "leaves a fresh usage stamp alone and rewrites a stale one" do
      {raw, key} = Fixtures.ApiKeys.create_api_key()

      assert %ApiKey{last_used_at: %DateTime{} = stamped} = ApiKeys.peek_api_key_by_secret(raw)
      assert %ApiKey{last_used_at: ^stamped} = ApiKeys.peek_api_key_by_secret(raw)
      assert Repo.reload!(key).last_used_at == stamped

      stale = Fixtures.ApiKeys.backdate_api_key_usage(Repo.reload!(key))

      assert %ApiKey{last_used_at: %DateTime{} = restamped} = ApiKeys.peek_api_key_by_secret(raw)
      assert DateTime.compare(restamped, stale.last_used_at) == :gt
    end

    test "returns nil for garbage" do
      refute ApiKeys.peek_api_key_by_secret("not-a-key")
      refute ApiKeys.peek_api_key_by_secret("")
    end

    test "returns nil after the key is revoked" do
      {_owner, account, subject} = owner_subject_pair()
      {raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {:ok, _} = ApiKeys.revoke_api_key(key, subject)

      refute ApiKeys.peek_api_key_by_secret(raw)
    end

    test "disabling one account rejects its key without affecting another account's key" do
      {_owner_a, account_a, subject_a} = owner_subject_pair()
      {_owner_b, account_b, _subject_b} = owner_subject_pair()
      {raw_a, key_a} = Fixtures.ApiKeys.create_api_key(account_id: account_a.id)
      {raw_b, key_b} = Fixtures.ApiKeys.create_api_key(account_id: account_b.id)

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(
                 account_a.id,
                 true,
                 "Temporary hold",
                 subject_a
               )

      refute ApiKeys.peek_api_key_by_secret(raw_a)
      assert is_nil(Repo.reload!(key_a).last_used_at)
      assert %ApiKey{id: id} = ApiKeys.peek_api_key_by_secret(raw_b)
      assert id == key_b.id
    end

    test "returns nil for an expired key" do
      {raw, key} = Fixtures.ApiKeys.create_api_key()
      Fixtures.ApiKeys.backdate_api_key_expiry(key)

      refute ApiKeys.peek_api_key_by_secret(raw)
    end

    test "returns nil for a membership-unbound key without recording usage" do
      {raw, key} = Fixtures.ApiKeys.create_api_key()
      key = Fixtures.ApiKeys.force_membership_unbound(key)

      refute ApiKeys.peek_api_key_by_secret(raw)
      refute Repo.reload!(key).last_used_at
    end

    test "rejects a stale credential when its membership is inactive" do
      {owner, _account, subject} = owner_subject_pair()
      {:ok, raw, key} = ApiKeys.create_key(%{name: "stale"}, subject)
      membership = Repo.reload!(owner)

      # Bypass Accounts' atomic revocation to model an inconsistent row left by
      # an older process that died after committing the membership change.
      Fixtures.Memberships.suspend_membership(membership)
      assert is_nil(Repo.reload!(key).revoked_at)

      refute ApiKeys.peek_api_key_by_secret(raw)
      refute ApiKeys.peek_api_key_by_id(key.id)
      refute Repo.reload!(key).last_used_at
    end

    test "an unresolved invitation cannot mint or authenticate a surviving key" do
      {owner, _account, subject} = owner_subject_pair()
      {:ok, raw, key} = ApiKeys.create_key(%{name: "pre-invitation"}, subject)
      membership = Repo.reload!(owner)
      {_token, digest} = Crypto.user_invite_token()

      pending =
        membership
        |> Ecto.Changeset.change(invitation_token_digest: digest, invitation_accepted_at: nil)
        |> Repo.update!()

      pending_subject = Fixtures.Subjects.subject_for(pending)

      assert pending_subject.role == nil

      assert ApiKeys.create_key(%{name: "while pending"}, pending_subject) ==
               {:error, :not_found}

      refute ApiKeys.peek_api_key_by_secret(raw)
      refute ApiKeys.peek_api_key_by_id(key.id)
      refute Repo.reload!(key).last_used_at
    end

    test "rejects a surviving export key after its membership loses the required role" do
      account = Fixtures.Accounts.create_account()
      Fixtures.Accounts.create_subscription(account, "team")
      admin_subject = member_subject(account, :admin)

      {:ok, raw, key} =
        ApiKeys.create_key(%{name: "stale export", kind: :audit_export}, admin_subject)

      {:ok, membership} =
        Accounts.fetch_active_membership(Repo, account.id, admin_subject.membership_id)

      Fixtures.Memberships.force_role(membership, "viewer")
      assert is_nil(Repo.reload!(key).revoked_at)

      refute ApiKeys.peek_api_key_by_secret(raw)
      refute ApiKeys.peek_api_key_by_id(key.id)
      refute Repo.reload!(key).last_used_at
    end

    test "directory authorization pending denies a non-owner key at both auth boundaries" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, raw, key} = ApiKeys.create_key(%{name: "pending"}, operator_subject)
      provider = Fixtures.SSO.create_identity_provider(account_id: account.id)

      assert {:ok, _version} =
               Accounts.mark_directory_authorization_pending(
                 Repo,
                 account.id,
                 provider.id,
                 [operator_subject.membership_id],
                 3
               )

      refute ApiKeys.peek_api_key_by_secret(raw)
      refute ApiKeys.peek_api_key_by_id(key.id)
      refute Repo.reload!(key).last_used_at
    end

    test "directory authorization pending keeps a human owner's key usable" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, raw, key} = ApiKeys.create_key(%{name: "owner"}, subject)
      provider = Fixtures.SSO.create_identity_provider(account_id: account.id)

      assert {:ok, _version} =
               Accounts.mark_directory_authorization_pending(
                 Repo,
                 account.id,
                 provider.id,
                 [subject.membership_id],
                 3
               )

      assert %ApiKey{id: id} = ApiKeys.peek_api_key_by_secret(raw)
      assert id == key.id
      assert %ApiKey{id: ^id} = ApiKeys.peek_api_key_by_id(key.id)
    end

    test "a successor's first use fails quietly when its account is disabled" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, source} = ApiKeys.create_key(%{name: "Source"}, subject)
      {:ok, raw, successor} = ApiKeys.rotate_api_key(source, subject)
      Fixtures.Accounts.disable_account(account)

      refute ApiKeys.peek_api_key_by_secret(raw)
      assert is_nil(Repo.reload!(successor).last_used_at)
      assert is_nil(Repo.reload!(source).revoked_at)
    end

    test "resolves a reissued live key when a soft-deleted key shares its prefix" do
      {raw, stale} = Fixtures.ApiKeys.create_api_key()

      stale
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
      |> Repo.update!()

      duplicate =
        Emisar.ApiKeys.ApiKey.Changeset.create(
          stale.account_id,
          stale.created_by_membership_id,
          stale.key_prefix,
          stale.key_hash,
          %{name: "reissued"}
        )
        |> Repo.insert!()

      assert %ApiKey{id: id} = ApiKeys.peek_api_key_by_secret(raw)
      assert id == duplicate.id
    end

    test "first use of an auto key clears the flag and audits api_key.bound" do
      {_owner, _account, subject} = owner_subject_pair()
      {:ok, raw, _key} = ApiKeys.mint_quick_key(subject)

      assert %ApiKey{} = bound = ApiKeys.peek_api_key_by_secret(raw)
      refute bound.auto_generated_at

      # Bound keys surface on the operator list from here on.
      assert {:ok, [visible], _} = ApiKeys.list_api_keys_for_account(subject)
      assert visible.id == bound.id

      {:ok, [event], _} =
        Emisar.Audit.list_events(subject, filter: [event_type: ["api_key.bound"]])

      assert event.target_id == bound.id
    end

    test "the first call broadcasts api_key.first_used once; later calls don't" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, raw, key} = ApiKeys.create_key(%{name: "agent"}, subject)
      ApiKeys.subscribe_account_api_keys(account.id)

      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(raw)
      assert_receive {:list_changed, :api_key, "api_key.first_used", id}
      assert id == key.id

      # A later call bumps last_used_at but is no longer a first call — no storm.
      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(raw)
      refute_receive {:list_changed, :api_key, "api_key.first_used", _}
    end

    test "first use of a rotation successor retires the replaced key and audits it" do
      {_owner, account, subject} = owner_subject_pair()
      {_old_raw, original} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {:ok, new_raw, successor} = ApiKeys.rotate_api_key(original, subject)

      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(new_raw)

      {:ok, retired} = ApiKeys.fetch_api_key_by_id(original.id, subject)
      assert %DateTime{} = retired.revoked_at
      refute ApiKeys.key_usable?(retired, DateTime.utc_now())

      {:ok, [event], _} =
        Emisar.Audit.list_events(subject,
          filter: [event_type: ["api_key.retired_by_rotation"]]
        )

      assert event.target_id == original.id
      assert event.actor_kind == "api_key"
      assert event.actor_id == successor.id
      assert event.payload["successor_id"] == successor.id
    end

    test "later uses of the successor never re-run the retirement sweep" do
      {_owner, account, subject} = owner_subject_pair()
      {_old_raw, original} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {:ok, new_raw, _successor} = ApiKeys.rotate_api_key(original, subject)

      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(new_raw)
      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(new_raw)

      {:ok, events, _} =
        Emisar.Audit.list_events(subject,
          filter: [event_type: ["api_key.retired_by_rotation"]]
        )

      assert length(events) == 1
    end

    test "a hand-revoked replaced key denies its successor without a retirement audit" do
      {_owner, account, subject} = owner_subject_pair()
      {_old_raw, original} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {:ok, new_raw, _successor} = ApiKeys.rotate_api_key(original, subject)
      {:ok, _revoked} = ApiKeys.revoke_api_key(original, subject)

      refute ApiKeys.peek_api_key_by_secret(new_raw)

      {:ok, events, _} =
        Emisar.Audit.list_events(subject,
          filter: [event_type: ["api_key.retired_by_rotation"]]
        )

      assert events == []
    end

    test "first use retires the whole abandoned chain, walking through dead middles" do
      # Rotate twice without ever using the middle key (the lost-secret case):
      # the last successor's first use retires BOTH ancestors.
      {_owner, account, subject} = owner_subject_pair()
      {_raw, original} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      {:ok, _middle_raw, middle} = ApiKeys.rotate_api_key(original, subject)
      {:ok, last_raw, _last} = ApiKeys.rotate_api_key(middle, subject)

      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(last_raw)

      {:ok, retired_middle} = ApiKeys.fetch_api_key_by_id(middle.id, subject)
      {:ok, retired_original} = ApiKeys.fetch_api_key_by_id(original.id, subject)
      assert %DateTime{} = retired_middle.revoked_at
      assert %DateTime{} = retired_original.revoked_at

      {:ok, events, _} =
        Emisar.Audit.list_events(subject,
          filter: [event_type: ["api_key.retired_by_rotation"]]
        )

      assert Enum.map(events, & &1.target_id) |> Enum.sort() ==
               Enum.sort([middle.id, original.id])
    end

    test "the retirement sweep never crosses accounts, even on a forged link" do
      {_owner_a, account_a, subject_a} = owner_subject_pair()
      {_owner_b, account_b, subject_b} = owner_subject_pair()
      {_raw_b, key_b} = Fixtures.ApiKeys.create_api_key(account_id: account_b.id)

      {raw_a, key_a} = Fixtures.ApiKeys.create_api_key(account_id: account_a.id)
      Fixtures.ApiKeys.force_replaces(key_a, key_b.id)

      # The forged successor still authenticates; the foreign key is untouched.
      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(raw_a)

      {:ok, untouched} = ApiKeys.fetch_api_key_by_id(key_b.id, subject_b)
      assert is_nil(untouched.revoked_at)

      {:ok, events_a, _} =
        Emisar.Audit.list_events(subject_a,
          filter: [event_type: ["api_key.retired_by_rotation"]]
        )

      assert events_a == []
    end
  end

  describe "create_backing_key/4" do
    test "inserts a non-expiring MCP key owned by the membership" do
      {owner, account, _subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      assert {:ok, %ApiKey{} = key} =
               ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      assert key.account_id == account.id
      assert key.created_by_membership_id == membership.id
      assert key.name == "OAuth: Claude"
      assert key.kind == :mcp
      # OAuth governs the lifecycle, so the backing key opts out of the 30-day
      # default expiry — it must not self-expire mid-refresh.
      assert is_nil(key.expires_at)
      assert ApiKeys.key_usable?(key, DateTime.utc_now())
    end

    test "the backing key resolves via the bearer auth boundary" do
      # create_backing_key DISCARDS the raw secret (the OAuth client never sees
      # it), so the resolution path under test is peek_api_key_by_id — the same
      # one the MCP auth plug uses for an OAuth access token.
      {owner, account, _subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, key} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Cursor")

      assert %ApiKey{id: id} = ApiKeys.peek_api_key_by_id(key.id)
      assert id == key.id
    end

    test "a key that acts as a service account records who consented" do
      account = Fixtures.Accounts.create_account()
      owner = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      {:ok, key} =
        ApiKeys.create_backing_key(account.id, service_account.id, "Ryker (OAuth)",
          issued_by_membership_id: owner.id
        )

      {:ok, own_key} =
        ApiKeys.create_backing_key(account.id, owner.id, "Claude (OAuth)",
          issued_by_membership_id: owner.id
        )

      assert key.issued_by_membership_id == owner.id
      assert own_key.issued_by_membership_id == nil
    end
  end

  describe "peek_api_key_issuer_id/1" do
    test "names who issued a key that acts as another member" do
      account = Fixtures.Accounts.create_account()
      owner = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          created_by_membership_id: service_account.id,
          issued_by_membership_id: owner.id
        )

      {_raw, own_key} = Fixtures.ApiKeys.create_api_key(created_by_membership_id: owner.id)

      assert ApiKeys.peek_api_key_issuer_id(key.id) == owner.id
      assert ApiKeys.peek_api_key_issuer_id(own_key.id) == nil
      assert ApiKeys.peek_api_key_issuer_id(Ecto.UUID.generate()) == nil
      assert ApiKeys.peek_api_key_issuer_id(nil) == nil
    end
  end

  describe "put_oauth_refresh_reuse_revocation/2" do
    test "revokes the exact OAuth backing key once inside the caller's transaction" do
      {owner, account, _subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, key} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      assert {:ok, %{oauth_backing_key_revocation: first}} =
               Ecto.Multi.new()
               |> ApiKeys.put_oauth_refresh_reuse_revocation(key.id)
               |> Repo.commit_multi()

      assert first.revoked?
      assert %ApiKey{revoked_at: %DateTime{}} = first.key
      assert is_nil(first.key.revoked_by_membership_id)

      assert {:ok, %{oauth_backing_key_revocation: second}} =
               Ecto.Multi.new()
               |> ApiKeys.put_oauth_refresh_reuse_revocation(key.id)
               |> Repo.commit_multi()

      refute second.revoked?
      assert second.key.id == key.id
    end

    test "rejects a non-OAuth key without mutating it" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "Operator key"}, subject)

      assert {:error, :not_found} =
               Ecto.Multi.new()
               |> ApiKeys.put_oauth_refresh_reuse_revocation(key.id)
               |> Repo.commit_multi()

      assert ApiKeys.key_usable?(Repo.reload!(key), DateTime.utc_now())
      assert key.account_id == account.id
    end
  end

  describe "peek_api_key_by_id/1" do
    test "returns a usable key, nil for revoked or unknown" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      assert %ApiKey{id: id} = ApiKeys.peek_api_key_by_id(key.id)
      assert id == key.id

      {:ok, _} = ApiKeys.revoke_api_key(key, subject)
      refute ApiKeys.peek_api_key_by_id(key.id)
      refute ApiKeys.peek_api_key_by_id(Ecto.UUID.generate())
    end

    test "returns nil for a membership-unbound OAuth backing key" do
      {_raw, key} = Fixtures.ApiKeys.create_api_key()
      key = Fixtures.ApiKeys.force_membership_unbound(key)

      refute ApiKeys.peek_api_key_by_id(key.id)
    end
  end

  describe "record_backing_key_usage/1" do
    test "stamps and broadcasts first use, keeps a fresh stamp, re-stamps a stale one" do
      {owner, account, _subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, key} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      refute key.last_used_at

      :ok = ApiKeys.subscribe_account_api_keys(account.id)

      # First OAuth call: last_used_at is set and the list reflows off "never used".
      assert %ApiKey{last_used_at: %DateTime{}} = ApiKeys.record_backing_key_usage(key)
      assert %DateTime{} = Repo.reload!(key).last_used_at
      assert_receive {:list_changed, :api_key, "api_key.first_used", key_id}
      assert key_id == key.id

      # A call inside the rewrite window leaves the fresh stamp alone.
      stamped = Repo.reload!(key)
      assert ApiKeys.record_backing_key_usage(stamped) == stamped
      assert Repo.reload!(key).last_used_at == stamped.last_used_at

      # A stale stamp is rewritten, without announcing a first use again.
      stale = Fixtures.ApiKeys.backdate_api_key_usage(stamped)
      assert %ApiKey{last_used_at: %DateTime{}} = ApiKeys.record_backing_key_usage(stale)
      restamped = Repo.reload!(key).last_used_at
      assert DateTime.compare(restamped, stale.last_used_at) == :gt

      refute_receive {:list_changed, :api_key, "api_key.first_used", _}
    end
  end

  describe "list_stale_oauth_backing_key_ids/1" do
    test "returns non-expiring, never-used MCP keys minted before the cutoff" do
      {owner, account, subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, backing} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      # An expiring operator key is not a backing key, so it's never a candidate.
      {:ok, _raw, _operator_key} = ApiKeys.create_key(%{name: "prod"}, subject)

      future = DateTime.add(DateTime.utc_now(), 3600, :second)
      assert ApiKeys.list_stale_oauth_backing_key_ids(future) == [backing.id]

      # A cutoff before it was minted means it's still in flight — excluded.
      past = DateTime.add(DateTime.utc_now(), -3600, :second)
      assert ApiKeys.list_stale_oauth_backing_key_ids(past) == []

      # Once it records a call it's no longer "never used".
      ApiKeys.record_backing_key_usage(backing)
      assert ApiKeys.list_stale_oauth_backing_key_ids(future) == []
    end
  end

  describe "delete_backing_keys/1" do
    test "deletes the given OAuth backing keys but never a real operator key" do
      {owner, account, subject} = owner_subject_pair()
      membership = Repo.reload!(owner)

      {:ok, backing} =
        ApiKeys.create_backing_key(account.id, membership.id, "OAuth: Claude")

      # An expiring operator key is NOT an OAuth backing key, so even with its id
      # passed the shape guard keeps it — a mis-passed id can't nuke a real key.
      {:ok, _raw, operator_key} = ApiKeys.create_key(%{name: "prod"}, subject)

      assert ApiKeys.delete_backing_keys([backing.id, operator_key.id]) === 1

      refute Repo.reload(backing)
      assert Repo.reload(operator_key)
    end

    test "an empty id list deletes nothing" do
      assert ApiKeys.delete_backing_keys([]) === 0
    end
  end

  describe "api_key_usable_in_account?/3" do
    test "locks and accepts only a live key in its own account" do
      {_owner, account, subject} = owner_subject_pair()
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "delayed run"}, subject)

      assert ApiKeys.api_key_usable_in_account?(Repo, key.id, account.id)
      refute ApiKeys.api_key_usable_in_account?(Repo, key.id, Ecto.UUID.generate())

      assert {:ok, _revoked} = ApiKeys.revoke_api_key(key, subject)
      refute ApiKeys.api_key_usable_in_account?(Repo, key.id, account.id)
    end

    test "rejects a surviving key after its originating membership loses key authority" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "delayed run"}, operator_subject)

      {:ok, membership} =
        Accounts.fetch_active_membership(Repo, account.id, operator_subject.membership_id)

      Fixtures.Memberships.force_role(membership, "viewer")
      assert is_nil(Repo.reload!(key).revoked_at)
      refute ApiKeys.api_key_usable_in_account?(Repo, key.id, account.id)
    end
  end

  describe "record_client_info/2" do
    setup do
      {_raw, key} = Fixtures.ApiKeys.create_api_key()
      %{key: key}
    end

    test "persists the sanitized clientInfo map", %{key: key} do
      assert {:ok, updated} =
               ApiKeys.record_client_info(key, %{"name" => "Claude Code", "version" => "1.0"})

      assert updated.last_client_info == %{"name" => "Claude Code", "version" => "1.0"}
    end

    test "rejects a non-map payload", %{key: key} do
      assert ApiKeys.record_client_info(key, "junk") == {:error, :invalid}
    end
  end

  describe "no_agents?/1" do
    test "is true when the account has no live MCP key, false once one exists" do
      {_owner, account, subject} = owner_subject_pair()

      # No keys yet → nudge the operator to connect an agent.
      assert ApiKeys.no_agents?(subject)

      {_raw, _key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)
      refute ApiKeys.no_agents?(subject)
    end

    test "ignores audit-export and unused auto-generated keys until an MCP client connects" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")

      {:ok, _raw, _export_key} =
        ApiKeys.create_key(%{name: "SIEM", kind: :audit_export}, subject)

      assert ApiKeys.no_agents?(subject)

      {:ok, quick_raw, _quick_key} = ApiKeys.mint_quick_key(subject)
      assert ApiKeys.no_agents?(subject)

      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(quick_raw)
      refute ApiKeys.no_agents?(subject)
    end

    test "a fully-revoked account reads as no agents again (the nudge returns)" do
      {_owner, account, subject} = owner_subject_pair()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      refute ApiKeys.no_agents?(subject)

      {:ok, _} = ApiKeys.revoke_api_key(key, subject)
      assert ApiKeys.no_agents?(subject)
    end

    test "an expired key stops counting as an agent (the nudge returns)" do
      # "Live" has to mean what `key_usable?/2` and the Agents page mean by it,
      # expiry included. Counting an expired key as an agent left the nav silent
      # while the Agents page itself showed "Connect an agent".
      {_owner, account, subject} = owner_subject_pair()
      {_raw, key} = Fixtures.ApiKeys.create_api_key(account_id: account.id)

      refute ApiKeys.no_agents?(subject)

      Fixtures.ApiKeys.backdate_api_key_expiry(key)
      assert ApiKeys.no_agents?(subject)
    end

    test "is account-scoped — another account's key doesn't clear this account's nudge" do
      {_owner_a, _account_a, subject_a} = owner_subject_pair()
      account_b = Fixtures.Accounts.create_account()
      {_raw, _key_b} = Fixtures.ApiKeys.create_api_key(account_id: account_b.id)

      # B has a key, but A still has none → A's nudge stays on.
      assert ApiKeys.no_agents?(subject_a)
    end

    test "returns false (no nudge) for a subject that can't view keys" do
      # The runner (websocket) subject holds no view_api_keys permission, so the
      # nudge is suppressed (false) rather than leaking an existence signal —
      # even though this account genuinely has no agents.
      account = Fixtures.Accounts.create_account()
      subject = Fixtures.Subjects.permissionless_subject(account)

      refute ApiKeys.no_agents?(subject)
    end
  end

  describe "client_label/1" do
    test "renders the operator-facing label for a device-grant client id" do
      assert ApiKeys.client_label("emisar-mcp-cli") == "Emisar CLI"
      assert ApiKeys.client_label("claude-code") == "Claude Code"
      assert ApiKeys.client_label("cursor") == "Cursor"
    end
  end

  describe "device_grant_ttl_s/0" do
    test "reports the grant lifetime the API layer advertises as expires_in" do
      assert ApiKeys.device_grant_ttl_s() == 15 * 60
    end
  end

  describe "open_device_grant/2" do
    test "opens a pending, account-less grant and returns the raw codes exactly once" do
      context = %RequestContext{ip_address: "203.0.113.9"}

      assert {:ok, device_code, user_code, grant} =
               ApiKeys.open_device_grant(["emisar-mcp-cli", "cursor"], context)

      assert String.starts_with?(device_code, "emdg-")
      assert user_code =~ ~r/^[2-9ABCDEFGHJKMNPQRSTVWXYZ]{4}-[2-9ABCDEFGHJKMNPQRSTVWXYZ]{4}$/
      assert grant.status == :pending
      assert grant.requested_clients == ["emisar-mcp-cli", "cursor"]
      assert grant.requester_ip == "203.0.113.9"
      assert is_nil(grant.account_id)

      # Only digests persist — the row can never reproduce the codes.
      assert grant.device_code_digest == Crypto.mcp_device_code_digest(device_code)
      assert grant.user_code_digest == Crypto.mcp_device_user_code_digest(user_code)
      assert DateTime.compare(grant.expires_at, DateTime.utc_now()) == :gt
    end

    test "rejects unknown clients and an empty client list" do
      assert {:error, changeset} = ApiKeys.open_device_grant(["netscape"], %RequestContext{})
      assert "has an invalid entry" in errors_on(changeset).requested_clients

      assert {:error, changeset} = ApiKeys.open_device_grant([], %RequestContext{})
      assert "can't be blank" in errors_on(changeset).requested_clients
    end

    test "duplicate client entries collapse to one" do
      assert {:ok, _device_code, _user_code, grant} =
               ApiKeys.open_device_grant(["codex", "codex"], %RequestContext{})

      assert grant.requested_clients == ["codex"]
    end
  end

  describe "fetch_pending_device_grant_by_user_code/2" do
    test "finds the pending grant, normalizing case and separators" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      typed = user_code |> String.replace("-", " ") |> String.downcase()
      grant_id = grant.id

      assert {:ok, %DeviceGrant{id: ^grant_id}} =
               ApiKeys.fetch_pending_device_grant_by_user_code(typed, subject)
    end

    test "an expired or unknown code is :not_found" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      Fixtures.ApiKeys.backdate_device_grant_expiry(grant)

      assert ApiKeys.fetch_pending_device_grant_by_user_code(user_code, subject) ==
               {:error, :not_found}

      assert ApiKeys.fetch_pending_device_grant_by_user_code("XXXX-XXXX", subject) ==
               {:error, :not_found}
    end

    test "a viewer (no issue_quick_key permission) is refused with :unauthorized" do
      account = Fixtures.Accounts.create_account()
      viewer = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      subject = Fixtures.Subjects.subject_for(viewer)

      assert ApiKeys.fetch_pending_device_grant_by_user_code("XXXX-XXXX", subject) ==
               {:error, :unauthorized}
    end
  end

  describe "approve_device_grant/2" do
    test "binds the approver's account + identity and writes the audit event" do
      {_owner, account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      assert {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      assert approved.status == :approved
      assert approved.account_id == account.id
      assert approved.approved_by_membership_id == subject.membership_id

      {:ok, events, _meta} =
        Audit.list_events(subject, filter: [event_type: ["api_key.device_grant_approved"]])

      assert [event] = events
      assert event.target_kind == "device_grant"
      assert event.target_id == approved.id
      assert event.target_label == "Claude Code"
      assert event.payload["requested_clients"] == ["claude-code"]
    end

    test "a grant approves exactly once — a second approve (or after deny) is :not_found" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      assert {:ok, _approved} = ApiKeys.approve_device_grant(grant, subject)
      assert ApiKeys.approve_device_grant(grant, subject) == {:error, :not_found}
    end

    test "an expired grant cannot be approved" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      Fixtures.ApiKeys.backdate_device_grant_expiry(grant)

      assert ApiKeys.approve_device_grant(grant, subject) == {:error, :not_found}
    end

    test "a viewer (no issue_quick_key permission) is refused with :unauthorized" do
      account = Fixtures.Accounts.create_account()
      viewer = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      subject = Fixtures.Subjects.subject_for(viewer)

      assert ApiKeys.approve_device_grant(%DeviceGrant{}, subject) == {:error, :unauthorized}
    end

    test "an unresolved invitation cannot approve a device grant from a stale subject" do
      {owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      membership = Repo.reload!(owner)
      {_token, digest} = Crypto.user_invite_token()

      membership
      |> Ecto.Changeset.change(invitation_token_digest: digest, invitation_accepted_at: nil)
      |> Repo.update!()

      assert ApiKeys.approve_device_grant(grant, subject) == {:error, :unauthorized}
      assert Repo.reload!(grant).status == :pending
      refute Repo.one(Audit.Event)
    end
  end

  describe "deny_device_grant/2" do
    test "records the denier and writes the audit event" do
      {_owner, account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["cursor"], %RequestContext{})

      assert {:ok, denied} = ApiKeys.deny_device_grant(grant, subject)
      assert denied.status == :denied
      assert denied.account_id == account.id
      assert denied.approved_by_membership_id == subject.membership_id

      {:ok, events, _meta} =
        Audit.list_events(subject, filter: [event_type: ["api_key.device_grant_denied"]])

      assert [event] = events
      assert event.target_id == denied.id
      assert event.target_label == "Cursor"
    end

    test "a denied grant cannot then be approved" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["cursor"], %RequestContext{})

      assert {:ok, _denied} = ApiKeys.deny_device_grant(grant, subject)
      assert ApiKeys.approve_device_grant(grant, subject) == {:error, :not_found}
    end

    test "a viewer (no issue_quick_key permission) is refused with :unauthorized" do
      account = Fixtures.Accounts.create_account()
      viewer = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      subject = Fixtures.Subjects.subject_for(viewer)

      assert ApiKeys.deny_device_grant(%DeviceGrant{}, subject) == {:error, :unauthorized}
    end

    test "an unresolved invitation cannot deny a device grant from a stale subject" do
      {owner, _account, subject} = owner_subject_pair()

      {:ok, _device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      membership = Repo.reload!(owner)
      {_token, digest} = Crypto.user_invite_token()

      membership
      |> Ecto.Changeset.change(invitation_token_digest: digest, invitation_accepted_at: nil)
      |> Repo.update!()

      assert ApiKeys.deny_device_grant(grant, subject) == {:error, :unauthorized}
      assert Repo.reload!(grant).status == :pending
      refute Repo.one(Audit.Event)
    end
  end

  describe "claim_device_grant/1" do
    test "an approved grant mints one auto key per client in the approver's account — once" do
      {_owner, account, subject} = owner_subject_pair()
      # A second tenant proves account scoping: nothing may land there.
      other_account = Fixtures.Accounts.create_account()

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["emisar-mcp-cli", "cursor"], %RequestContext{})

      {:ok, _approved} = ApiKeys.approve_device_grant(grant, subject)

      assert {:ok,
              %{
                account_id: account_id,
                account_slug: account_slug,
                account_name: account_name,
                client_keys: client_keys
              }} =
               ApiKeys.claim_device_grant(device_code)

      assert account_id == account.id
      assert account_slug == account.slug
      assert account_name == account.name
      assert client_keys |> Map.keys() |> Enum.sort() == ["cursor", "emisar-mcp-cli"]

      keys = Repo.all(ApiKey)
      assert length(keys) == 2
      assert Enum.all?(keys, &(&1.account_id == account.id))
      refute Enum.any?(keys, &(&1.account_id == other_account.id))
      assert Enum.all?(keys, &ApiKey.auto_unused?/1)
      assert keys |> Enum.map(& &1.name) |> Enum.sort() == ["Cursor", "Emisar CLI"]

      # The delivered secrets authenticate (first use promotes the key).
      assert %ApiKey{} = ApiKeys.peek_api_key_by_secret(client_keys["emisar-mcp-cli"])

      # Delivery is single-shot — a second poll never re-issues secrets.
      assert ApiKeys.claim_device_grant(device_code) == {:error, :invalid_grant}
    end

    test "each minted key gets an api_key.created audit row naming the approver" do
      {_owner, _account, subject} = owner_subject_pair()
      context = %RequestContext{ip_address: "203.0.113.9"}

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code", "cursor"], context)

      {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      assert {:ok, %{client_keys: _client_keys}} = ApiKeys.claim_device_grant(device_code)

      {:ok, events, _meta} =
        Audit.list_events(subject, filter: [event_type: ["api_key.created"]])

      keys_by_id = Map.new(Repo.all(ApiKey), &{&1.id, &1})
      assert length(events) == 2

      for event <- events do
        key = Map.fetch!(keys_by_id, event.target_id)
        assert event.actor_kind == "membership"
        assert event.actor_id == subject.membership_id
        assert event.target_label == key.name
        assert event.payload["prefix"] == key.key_prefix
        assert event.payload["kind"] == "mcp"
        assert event.payload["device_grant_id"] == approved.id
        assert event.payload["requester_ip"] == "203.0.113.9"
      end
    end

    test "a pending grant polls as :authorization_pending; unknown codes as :invalid_grant" do
      {:ok, device_code, _user_code, _grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      assert ApiKeys.claim_device_grant(device_code) == {:error, :authorization_pending}
      assert ApiKeys.claim_device_grant("emdg-unknown") == {:error, :invalid_grant}
    end

    test "a denied grant polls as :access_denied" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, _denied} = ApiKeys.deny_device_grant(grant, subject)

      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
    end

    test "an expired grant polls as :expired_token — even after approval" do
      {_owner, _account, subject} = owner_subject_pair()

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      Fixtures.ApiKeys.backdate_device_grant_expiry(approved)

      assert ApiKeys.claim_device_grant(device_code) == {:error, :expired_token}
      # No keys minted for the dead grant.
      assert Repo.all(ApiKey) == []
    end

    test "a current viewer role kills a surviving approved grant at claim" do
      account = Fixtures.Accounts.create_account()

      membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator"
        )

      subject = Fixtures.Subjects.subject_for(membership)

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      Fixtures.Memberships.force_role(membership, "viewer")

      # The direct fixture change deliberately skips the normal after-commit
      # invalidation, proving the claim boundary itself rechecks current role.
      assert Repo.reload!(approved).status == :approved
      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
      assert Repo.all(ApiKey) == []
    end

    test "pending directory authorization fails closed at claim" do
      account = Fixtures.Accounts.create_account()

      membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator"
        )

      subject = Fixtures.Subjects.subject_for(membership)

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      provider = Fixtures.SSO.create_identity_provider(account_id: account.id)

      assert {:ok, _version} =
               Accounts.mark_directory_authorization_pending(
                 Repo,
                 account.id,
                 provider.id,
                 [membership.id],
                 3
               )

      assert is_integer(Repo.reload!(membership).directory_authorization_pending_version)
      assert Repo.reload!(approved).status == :approved
      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
      assert Repo.all(ApiKey) == []
      refute Enum.any?(Repo.all(Audit.Event), &(&1.event_type == "api_key.created"))
    end

    test "an unresolved invitation fails closed at claim" do
      {owner, _account, subject} = owner_subject_pair()

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      membership = Repo.reload!(owner)
      {_token, digest} = Crypto.user_invite_token()

      pending =
        membership
        |> Ecto.Changeset.change(invitation_token_digest: digest, invitation_accepted_at: nil)
        |> Repo.update!()

      assert Accounts.membership_invitation_pending?(pending)
      assert Repo.reload!(approved).status == :approved
      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
      assert Repo.all(ApiKey) == []
    end

    test "pending directory authorization does not demote a human owner at claim" do
      {_owner, account, subject} = owner_subject_pair()

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, _approved} = ApiKeys.approve_device_grant(grant, subject)
      provider = Fixtures.SSO.create_identity_provider(account_id: account.id)

      assert {:ok, _version} =
               Accounts.mark_directory_authorization_pending(
                 Repo,
                 account.id,
                 provider.id,
                 [subject.membership_id],
                 3
               )

      assert {:ok, %{client_keys: %{"claude-code" => _raw}}} =
               ApiKeys.claim_device_grant(device_code)
    end

    test "a current suspension kills a surviving approved grant at claim" do
      account = Fixtures.Accounts.create_account()

      membership =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator"
        )

      subject = Fixtures.Subjects.subject_for(membership)

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, approved} = ApiKeys.approve_device_grant(grant, subject)
      Fixtures.Memberships.suspend_membership(membership)

      assert Repo.reload!(approved).status == :approved
      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
      assert Repo.all(ApiKey) == []
    end

    test "a removed approver membership kills the claim" do
      account = Fixtures.Accounts.create_account()

      membership = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

      subject = Fixtures.Subjects.subject_for(membership)

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, _approved} = ApiKeys.approve_device_grant(grant, subject)
      Fixtures.Memberships.mark_membership_as_deleted(membership)

      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
      assert Repo.all(ApiKey) == []
    end

    test "a disabled account cannot claim, and re-enable preserves the approved grant" do
      {_owner, account, subject} = owner_subject_pair()

      {:ok, device_code, _user_code, grant} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      assert {:ok, _approved} = ApiKeys.approve_device_grant(grant, subject)

      assert {:ok, _account} =
               Emisar.Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      assert ApiKeys.claim_device_grant(device_code) == {:error, :access_denied}
      assert Repo.all(ApiKey) == []

      assert {:ok, %{disabled: false}} =
               Emisar.Admin.execute("emisar.admin.account.enable", [
                 "account=#{account.slug}",
                 "reason=Hold resolved"
               ])

      assert {:ok, %{client_keys: %{"claude-code" => _raw_key}}} =
               ApiKeys.claim_device_grant(device_code)
    end
  end

  describe "cleanup_device_grants/1" do
    test "expires overdue pending grants and deletes rows past retention" do
      {:ok, _device_code, _user_code, overdue} =
        ApiKeys.open_device_grant(["claude-code"], %RequestContext{})

      {:ok, _device_code, _user_code, fresh} =
        ApiKeys.open_device_grant(["cursor"], %RequestContext{})

      {:ok, _device_code, _user_code, ancient} =
        ApiKeys.open_device_grant(["codex"], %RequestContext{})

      Fixtures.ApiKeys.backdate_device_grant_expiry(overdue)

      two_days_ago = DateTime.add(DateTime.utc_now(), -2 * 24 * 3_600, :second)
      Fixtures.ApiKeys.backdate_device_grant_inserted_at(ancient, two_days_ago)

      assert ApiKeys.cleanup_device_grants() == {1, 1}

      assert Repo.reload(overdue).status == :expired
      assert Repo.reload(fresh).status == :pending
      refute Repo.reload(ancient)
    end

    test "an idle sweep is a no-op" do
      assert ApiKeys.cleanup_device_grants() == {0, 0}
    end
  end

  describe "expiry_warning/2" do
    test "warns only inside the last week, naming no service account for a member's key" do
      {_owner, _account, subject} = owner_subject_pair()
      now = DateTime.utc_now()
      soon = DateTime.add(now, 3, :day)
      {:ok, _raw, ending} = ApiKeys.create_key(%{name: "ending", expires_at: soon}, subject)
      {:ok, _raw, steady} = ApiKeys.create_key(%{name: "steady"}, subject)

      assert ApiKeys.expiry_warning(ending, now) ==
               %{expires_at: ending.expires_at, service_account: nil}

      assert ApiKeys.expiry_warning(steady, now) == nil
    end

    test "a service account's key names that service account" do
      account = Fixtures.Accounts.create_account()
      owner = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")
      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      {_raw, key} =
        Fixtures.ApiKeys.create_api_key(
          created_by_membership_id: service_account.id,
          issued_by_membership_id: owner.id,
          expires_at: DateTime.add(DateTime.utc_now(), 3, :day)
        )

      assert %{service_account: %Accounts.Membership{id: id}} =
               ApiKeys.expiry_warning(key, DateTime.utc_now())

      assert id == service_account.id
    end

    test "never warns an OAuth backing key or an audit-export token" do
      {_owner, account, subject} = owner_subject_pair()
      Fixtures.Accounts.create_subscription(account, "team")
      now = DateTime.utc_now()

      {:ok, backing} =
        ApiKeys.create_backing_key(account.id, subject.membership_id, "Claude (OAuth)")

      {:ok, _raw, export} =
        ApiKeys.create_key(
          %{name: "siem", kind: :audit_export, expires_at: DateTime.add(now, 3, :day)},
          subject
        )

      assert ApiKeys.expiry_warning(backing, now) == nil
      assert ApiKeys.expiry_warning(export, now) == nil
    end
  end

  describe "list_keys_due_for_expiry_notice/2" do
    test "lists each connection's current key in its last week, paging by id" do
      {_owner, _account, subject} = owner_subject_pair()
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, _raw, first} = ApiKeys.create_key(%{name: "first", expires_at: soon}, subject)
      {:ok, _raw, second} = ApiKeys.create_key(%{name: "second", expires_at: soon}, subject)
      {:ok, _raw, _far} = ApiKeys.create_key(%{name: "far"}, subject)
      {:ok, _raw, rotated} = ApiKeys.rotate_api_key(second, subject)
      now = DateTime.utc_now()

      listed = ApiKeys.list_keys_due_for_expiry_notice(now)
      assert Enum.map(listed, & &1.id) == Enum.sort([first.id, rotated.id])
      assert Enum.all?(listed, &(&1.account.id == first.account_id))

      [head | _rest] = listed

      assert ApiKeys.list_keys_due_for_expiry_notice(now, limit: 1, after_key_id: head.id) ==
               tl(listed)
    end

    test "leaves out a warned connection and another account's disabled workspace" do
      {_owner, _account, subject} = owner_subject_pair()
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, _raw, warned} = ApiKeys.create_key(%{name: "warned", expires_at: soon}, subject)
      assert {:ok, _stamped} = ApiKeys.mark_expiry_notice_sent(warned)

      {_owner_b, account_b, subject_b} = owner_subject_pair()
      {:ok, _raw, _held} = ApiKeys.create_key(%{name: "held", expires_at: soon}, subject_b)

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(account_b.id, true, "Hold", subject_b)

      assert ApiKeys.list_keys_due_for_expiry_notice(DateTime.utc_now()) == []
    end
  end

  describe "mark_expiry_notice_sent/1" do
    test "stamps once; a repeat, a revoked key, and a key rotated since listing are refused" do
      {_owner, _account, subject} = owner_subject_pair()
      soon = DateTime.add(DateTime.utc_now(), 3, :day)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "once", expires_at: soon}, subject)

      assert {:ok, %ApiKey{expiry_notice_sent_at: %DateTime{}}} =
               ApiKeys.mark_expiry_notice_sent(key)

      assert ApiKeys.mark_expiry_notice_sent(key) == {:error, :already_notified}

      {:ok, _raw, gone} = ApiKeys.create_key(%{name: "gone", expires_at: soon}, subject)
      {:ok, revoked} = ApiKeys.revoke_api_key(gone, subject)
      assert ApiKeys.mark_expiry_notice_sent(revoked) == {:error, :already_notified}

      {:ok, _raw, listed} = ApiKeys.create_key(%{name: "listed", expires_at: soon}, subject)
      {:ok, _raw, _successor} = ApiKeys.rotate_api_key(listed, subject)
      assert ApiKeys.mark_expiry_notice_sent(listed) == {:error, :rotated}
    end
  end

  describe "subject_can_view_api_keys?/1" do
    test "true for a viewer, false for a billing_manager (the nav gate)" do
      account = Fixtures.Accounts.create_account()

      viewer_subject =
        Fixtures.Subjects.subject_for(
          Fixtures.Memberships.create_membership(account_id: account.id, role: :viewer)
        )

      billing_manager_subject =
        Fixtures.Subjects.subject_for(
          Fixtures.Memberships.create_membership(account_id: account.id, role: :billing_manager)
        )

      assert ApiKeys.subject_can_view_api_keys?(viewer_subject)
      refute ApiKeys.subject_can_view_api_keys?(billing_manager_subject)
    end
  end

  describe "subject_can_issue_quick_key?/1" do
    test "operators and above can quick-mint; viewers cannot" do
      account = Fixtures.Accounts.create_account()

      operator =
        Fixtures.Subjects.subject_for(
          Fixtures.Memberships.create_membership(account_id: account.id, role: :operator)
        )

      viewer =
        Fixtures.Subjects.subject_for(
          Fixtures.Memberships.create_membership(account_id: account.id, role: :viewer)
        )

      assert ApiKeys.subject_can_issue_quick_key?(operator)
      refute ApiKeys.subject_can_issue_quick_key?(viewer)
    end
  end

  describe "subject_can_manage_api_keys?/1" do
    test "is true for an owner and an admin (they hold manage_api_keys)" do
      {_owner, account, owner_subject} = owner_subject_pair()
      admin = Fixtures.Memberships.create_membership(account_id: account.id, role: "admin")

      admin_subject = Fixtures.Subjects.subject_for(admin)

      assert ApiKeys.subject_can_manage_api_keys?(owner_subject)
      assert ApiKeys.subject_can_manage_api_keys?(admin_subject)
    end

    test "is false for an operator and a viewer" do
      {_owner, account, _owner_subject} = owner_subject_pair()
      operator = Fixtures.Memberships.create_membership(account_id: account.id, role: "operator")

      viewer = Fixtures.Memberships.create_membership(account_id: account.id, role: "viewer")

      operator_subject = Fixtures.Subjects.subject_for(operator)
      viewer_subject = Fixtures.Subjects.subject_for(viewer)

      refute ApiKeys.subject_can_manage_api_keys?(operator_subject)
      refute ApiKeys.subject_can_manage_api_keys?(viewer_subject)
    end
  end

  describe "subject_can_revoke_member_keys?/2" do
    test "true for a manager on any member, and for a member on themselves" do
      {_owner, account, subject} = owner_subject_pair()
      operator_subject = member_subject(account, :operator)

      assert ApiKeys.subject_can_revoke_member_keys?(operator_subject.membership_id, subject)

      assert ApiKeys.subject_can_revoke_member_keys?(
               operator_subject.membership_id,
               operator_subject
             )
    end

    test "false for a member on another member's keys" do
      account = Fixtures.Accounts.create_account()
      target_subject = member_subject(account, :operator)
      operator_subject = member_subject(account, :operator)

      refute ApiKeys.subject_can_revoke_member_keys?(
               target_subject.membership_id,
               operator_subject
             )
    end
  end

  describe "subject_can_manage_api_key?/2" do
    test "is true for a manager on any key in the account" do
      {_owner, account, owner_subject} = owner_subject_pair()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "theirs"}, operator_subject)

      assert ApiKeys.subject_can_manage_api_key?(key, owner_subject)
    end

    test "is true on your own key and false on a teammate's" do
      {_owner, account, owner_subject} = owner_subject_pair()
      operator_subject = member_subject(account, :operator)

      {:ok, _raw, own_key} = ApiKeys.create_key(%{name: "mine"}, operator_subject)
      {:ok, _raw, owners_key} = ApiKeys.create_key(%{name: "theirs"}, owner_subject)

      assert ApiKeys.subject_can_manage_api_key?(own_key, operator_subject)
      refute ApiKeys.subject_can_manage_api_key?(owners_key, operator_subject)
    end

    test "is false for a viewer on the key they minted before being demoted" do
      account = Fixtures.Accounts.create_account()
      operator_subject = member_subject(account, :operator)
      {:ok, _raw, key} = ApiKeys.create_key(%{name: "inherited"}, operator_subject)

      membership =
        Repo.reload!(operator_subject.actor)
        |> Fixtures.Memberships.force_role("viewer")

      refute ApiKeys.subject_can_manage_api_key?(
               key,
               Fixtures.Subjects.subject_for(membership)
             )
    end
  end

  defp set_key(key, changes), do: key |> Ecto.Changeset.change(changes) |> Repo.update!()

  def repo_query(_event, _measurements, _metadata, owner) do
    if self() == owner, do: send(owner, :repo_query)
  end
end
