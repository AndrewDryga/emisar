defmodule Emisar.ApiKeys.Jobs.ExpiryNoticesTest do
  use Emisar.DataCase, async: true
  alias Emisar.{Accounts, ApiKeys, Fixtures, Repo}
  alias Emisar.ApiKeys.Jobs.ExpiryNotices

  defp in_days(days), do: DateTime.add(DateTime.utc_now(), days, :day)

  defp owner_key(expires_at, opts \\ []) do
    account =
      Fixtures.Accounts.create_account(name: Keyword.get(opts, :account_name, "Fleet Ops"))

    owner =
      Fixtures.Memberships.create_membership(
        account_id: account.id,
        role: "owner",
        display_name: "Olivia Owner"
      )

    {_raw, key} =
      Fixtures.ApiKeys.create_api_key(
        created_by_membership_id: owner.id,
        name: "Claude Code (laptop)",
        expires_at: expires_at
      )

    %{account: account, owner: owner, key: key}
  end

  describe "the week before an agent key expires" do
    test "emails the key's member once, a week before its access ends" do
      %{account: account, owner: owner, key: key} = owner_key(in_days(3))

      assert ExpiryNotices.execute([]) == :ok

      day = Calendar.strftime(key.expires_at, "%-d %b %Y")
      assert_received {:email, email}
      assert email.to == [{"", owner.email}]
      assert email.subject == "An agent key expires on #{day}"
      assert email.text_body =~ "Hi Olivia Owner,"
      assert email.text_body =~ "An agent key expires on #{day}"
      assert email.text_body =~ "Claude Code (laptop)"
      assert email.text_body =~ "Fleet Ops"
      assert email.text_body =~ "Rotation doesn't extend a key."
      assert email.text_body =~ "/app/#{account.slug}/agents"
      assert email.html_body =~ "Open AI agents"
      assert Repo.reload!(key).expiry_notice_sent_at

      assert ExpiryNotices.execute([]) == :ok
      refute_received {:email, _again}
    end

    test "leaves keys outside the last week, expired, revoked, and never-used quick keys alone" do
      %{owner: owner} = owner_key(in_days(30))
      subject = Fixtures.Subjects.subject_for(owner)

      {:ok, _raw, expired} = ApiKeys.create_key(%{name: "lapsed"}, subject)
      Fixtures.ApiKeys.backdate_api_key_expiry(expired)

      {:ok, _raw, revoked} = ApiKeys.create_key(%{name: "gone", expires_at: in_days(3)}, subject)
      {:ok, _revoked} = ApiKeys.revoke_api_key(revoked, subject)

      {:ok, _raw, quick} = ApiKeys.mint_quick_key(subject)
      Fixtures.ApiKeys.backdate_api_key_expiry(quick, in_days(3))

      assert ExpiryNotices.execute([]) == :ok
      refute_received {:email, _email}
    end

    test "warns once per connection: a rotated key's successor carries the warning" do
      %{owner: owner, key: key} = owner_key(in_days(3))
      subject = Fixtures.Subjects.subject_for(owner)
      {:ok, _raw, successor} = ApiKeys.rotate_api_key(key, subject)

      assert ExpiryNotices.execute([]) == :ok

      assert_received {:email, _email}
      refute_received {:email, _second}
      assert Repo.reload!(successor).expiry_notice_sent_at
      assert Repo.reload!(key).expiry_notice_sent_at == nil
    end

    test "a rotation between listing and claiming leaves the warning to the successor" do
      %{owner: owner, key: key} = owner_key(in_days(3))
      subject = Fixtures.Subjects.subject_for(owner)
      assert [listed] = ApiKeys.list_keys_due_for_expiry_notice(DateTime.utc_now())
      {:ok, _raw, successor} = ApiKeys.rotate_api_key(key, subject)

      assert ApiKeys.mark_expiry_notice_sent(listed) == {:error, :rotated}
      assert ExpiryNotices.execute([]) == :ok

      assert_received {:email, _email}
      refute_received {:email, _second}
      assert Repo.reload!(successor).expiry_notice_sent_at
      assert Repo.reload!(key).expiry_notice_sent_at == nil
    end

    test "revoking a warned successor does not warn about the same expiry again" do
      %{owner: owner, key: key} = owner_key(in_days(3))
      subject = Fixtures.Subjects.subject_for(owner)
      {:ok, _raw, successor} = ApiKeys.rotate_api_key(key, subject)

      assert ExpiryNotices.execute([]) == :ok
      assert_received {:email, _email}

      {:ok, _revoked} = ApiKeys.revoke_api_key(successor, subject)

      assert ExpiryNotices.execute([]) == :ok
      refute_received {:email, _again}
    end

    test "a key whose unused successor was revoked is still warned" do
      %{owner: owner, key: key} = owner_key(in_days(3))
      subject = Fixtures.Subjects.subject_for(owner)
      {:ok, _raw, successor} = ApiKeys.rotate_api_key(key, subject)
      {:ok, _revoked} = ApiKeys.revoke_api_key(successor, subject)

      assert ExpiryNotices.execute([]) == :ok

      assert_received {:email, email}
      assert email.to == [{"", owner.email}]
      assert Repo.reload!(key).expiry_notice_sent_at
    end

    test "a service account's key warns the person who issued it" do
      account = Fixtures.Accounts.create_account()

      issuer =
        Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

      service_account = Fixtures.Memberships.create_service_account(account_id: account.id)

      {_raw, _key} =
        Fixtures.ApiKeys.create_api_key(
          created_by_membership_id: service_account.id,
          issued_by_membership_id: issuer.id,
          expires_at: in_days(3)
        )

      assert ExpiryNotices.execute([]) == :ok

      # The replacement must act as the service account, so the email links to
      # its own new-key page rather than to a personal key.
      assert_received {:email, email}
      assert email.to == [{"", issuer.email}]
      assert email.text_body =~ "create a new key for this service account"
      assert email.text_body =~ service_account.display_name

      assert email.text_body =~
               "/app/#{account.slug}/settings/service-accounts/#{service_account.id}/keys/new"

      refute email.text_body =~ "/app/#{account.slug}/agents"
    end

    test "each account's owner hears only about that account's key" do
      %{account: account_a, owner: owner_a} = owner_key(in_days(2), account_name: "Fleet A")
      %{account: account_b, owner: owner_b} = owner_key(in_days(4), account_name: "Fleet B")

      assert ExpiryNotices.execute([]) == :ok

      assert_received {:email, first}
      assert_received {:email, second}
      by_recipient = Map.new([first, second], fn email -> {email.to, email} end)

      email_a = by_recipient[[{"", owner_a.email}]]
      email_b = by_recipient[[{"", owner_b.email}]]
      assert email_a.text_body =~ "/app/#{account_a.slug}/agents"
      refute email_a.text_body =~ account_b.slug
      assert email_b.text_body =~ "/app/#{account_b.slug}/agents"
      refute email_b.text_body =~ account_a.slug
    end

    test "a disabled account's keys are not warned" do
      %{account: account, owner: owner} = owner_key(in_days(3))
      subject = Fixtures.Subjects.subject_for(owner)

      assert {:ok, _account} =
               Accounts.set_account_disabled_for_support(account.id, true, "Hold", subject)

      assert ExpiryNotices.execute([]) == :ok
      refute_received {:email, _email}
    end
  end
end
