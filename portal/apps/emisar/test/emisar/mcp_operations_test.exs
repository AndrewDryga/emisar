defmodule Emisar.MCPOperationsTest do
  use Emisar.DataCase, async: true
  alias Ecto.Multi
  alias Emisar.{ApiKeys, Auth, MCPOperations, Repo}
  alias Emisar.Fixtures

  @operation_id "op_724NN9NMDZ1T76NARWCKM5A0D6"
  @fingerprint String.duplicate("a", 64)
  @pack_ref "linux-core@1.0.0/sha256:" <> String.duplicate("b", 64)

  setup do
    account = Fixtures.Accounts.create_account()

    membership = Fixtures.Memberships.create_membership(account_id: account.id, role: "owner")

    owner_subject = Fixtures.Subjects.subject_for(membership)
    {:ok, _raw, key} = ApiKeys.create_key(%{name: "MCP"}, owner_subject)
    key_subject = Auth.Subject.for_api_key(key, account)

    %{
      account: account,
      key: key,
      key_subject: key_subject,
      owner_subject: owner_subject
    }
  end

  describe "reserve_in_multi/3" do
    test "reserves once and returns the winner for an exact replay", %{
      key_subject: key_subject
    } do
      attrs = action_operation_attrs()

      assert {:ok, first_multi} =
               MCPOperations.reserve_in_multi(Multi.new(), attrs, key_subject)

      assert {:ok, %{mcp_operation: %{operation: first, fresh?: true}}} =
               Repo.commit_multi(first_multi)

      assert {:ok, replay_multi} =
               MCPOperations.reserve_in_multi(Multi.new(), attrs, key_subject)

      assert {:ok, %{mcp_operation: %{operation: replay, fresh?: false}}} =
               Repo.commit_multi(replay_multi)

      assert replay.id == first.id
      assert replay.operation_id == @operation_id
      assert replay.action_id == "linux.uptime"
      assert replay.pack_ref == @pack_ref
    end

    test "rejects different facts or a different tool under the same identity", %{
      key_subject: key_subject
    } do
      reserve!(action_operation_attrs(), key_subject)

      changed = Map.put(action_operation_attrs(), :fingerprint, String.duplicate("c", 64))
      assert_operation_conflict(changed, key_subject)

      cross_tool = %{
        operation_id: @operation_id,
        tool: :create_runbook_draft,
        fingerprint: @fingerprint,
        resource_id: Ecto.UUID.generate(),
        resource_ref: "draft"
      }

      assert_operation_conflict(cross_tool, key_subject)
    end

    test "requires an API-client subject with the reserve permission", %{
      owner_subject: owner_subject
    } do
      assert MCPOperations.reserve_in_multi(
               Multi.new(),
               action_operation_attrs(),
               owner_subject
             ) == {:error, :unauthorized}
    end
  end

  describe "complete_draft_in_multi/3" do
    test "commits a snapshot once and does not recompute it on replay", %{key_subject: subject} do
      attrs = draft_operation_attrs()
      snapshot = %{draft_definition_sha256: @fingerprint, draft_live_version: 2}
      result = fn _changes -> snapshot end

      assert {:ok, multi} = MCPOperations.reserve_in_multi(Multi.new(), attrs, subject)
      assert {:ok, multi} = MCPOperations.complete_draft_in_multi(multi, result, subject)
      assert {:ok, %{mcp_draft_result: operation}} = Repo.commit_multi(multi)
      assert operation.draft_definition_sha256 == @fingerprint
      assert operation.draft_live_version == 2
      assert Repo.reload!(operation).draft_definition_sha256 == @fingerprint

      never = fn _changes -> flunk("a replay must not derive a new snapshot") end
      assert {:ok, multi} = MCPOperations.reserve_in_multi(Multi.new(), attrs, subject)
      assert {:ok, multi} = MCPOperations.complete_draft_in_multi(multi, never, subject)
      assert {:ok, %{mcp_draft_result: replay}} = Repo.commit_multi(multi)
      assert replay.draft_definition_sha256 == @fingerprint
      assert replay.draft_live_version == 2
    end

    test "an invalid result rolls back the reservation and its written resource", %{
      key_subject: subject,
      owner_subject: owner
    } do
      attrs = draft_operation_attrs()
      runbook_attrs = Fixtures.Runbooks.runbook_attrs(%{slug: attrs.resource_ref})

      changeset =
        Emisar.Runbooks.Runbook.Changeset.create(
          subject.account.id,
          owner.membership_id,
          runbook_attrs
        )

      assert {:ok, multi} = MCPOperations.reserve_in_multi(Multi.new(), attrs, subject)
      multi = Multi.insert(multi, :runbook, changeset)
      result = fn _changes -> %{draft_definition_sha256: "invalid"} end
      assert {:ok, multi} = MCPOperations.complete_draft_in_multi(multi, result, subject)
      assert {:error, changeset} = Repo.commit_multi(multi)
      assert "has invalid format" in errors_on(changeset).draft_definition_sha256
      refute Repo.exists?(MCPOperations.Operation)
      refute Repo.exists?(Emisar.Runbooks.Runbook)
    end

    test "requires an API client and the reserve permission", %{
      key_subject: subject,
      owner_subject: owner
    } do
      result = fn _changes -> %{draft_definition_sha256: @fingerprint} end
      denied = %{subject | permissions: MapSet.new()}

      assert MCPOperations.complete_draft_in_multi(Multi.new(), result, owner) ==
               {:error, :unauthorized}

      assert MCPOperations.complete_draft_in_multi(Multi.new(), result, denied) ==
               {:error, :unauthorized}
    end

    test "cannot complete a reservation owned by another lineage or account", %{
      key_subject: subject,
      owner_subject: owner
    } do
      {:ok, _raw, other_key} = ApiKeys.create_key(%{name: "Other lineage"}, owner)
      other_subject = Auth.Subject.for_api_key(other_key, subject.account)
      foreign_operation = Fixtures.MCPOperations.create_operation()
      own_operation = reserve!(draft_operation_attrs(), subject)
      result = fn _changes -> %{draft_definition_sha256: @fingerprint} end

      for {operation, caller} <- [{own_operation, other_subject}, {foreign_operation, subject}] do
        multi = Multi.put(Multi.new(), :mcp_operation, %{operation: operation, fresh?: true})
        assert {:ok, multi} = MCPOperations.complete_draft_in_multi(multi, result, caller)
        assert Repo.commit_multi(multi) == {:error, :not_found}
        assert Repo.reload!(operation).draft_definition_sha256 == nil
      end
    end
  end

  describe "operation_id/2" do
    test "is stable across retries and key rotation but isolated by request and lineage", %{
      account: account,
      key_subject: key_subject,
      owner_subject: owner_subject
    } do
      request = ~s({"jsonrpc":"2.0","id":7,"method":"tools/call"})
      operation_id = MCPOperations.operation_id(request, key_subject)

      assert operation_id =~ ~r/\Aop_[0-7][0-9A-HJKMNP-TV-Z]{25}\z/
      assert MCPOperations.operation_id(request, key_subject) == operation_id
      refute MCPOperations.operation_id(request <> " ", key_subject) == operation_id

      {:ok, _raw, successor} = ApiKeys.rotate_api_key(key_subject.actor, owner_subject)
      successor_subject = Auth.Subject.for_api_key(successor, account)
      assert MCPOperations.operation_id(request, successor_subject) == operation_id

      {:ok, _raw, other_key} = ApiKeys.create_key(%{name: "Other MCP"}, owner_subject)
      other_subject = Auth.Subject.for_api_key(other_key, account)
      refute MCPOperations.operation_id(request, other_subject) == operation_id

      foreign_account = Fixtures.Accounts.create_account()

      foreign_membership =
        Fixtures.Memberships.create_membership(
          account_id: foreign_account.id,
          role: "owner"
        )

      foreign_owner = Fixtures.Subjects.subject_for(foreign_membership)
      {:ok, _raw, foreign_key} = ApiKeys.create_key(%{name: "Foreign MCP"}, foreign_owner)
      foreign_subject = Auth.Subject.for_api_key(foreign_key, foreign_account)
      refute MCPOperations.operation_id(request, foreign_subject) == operation_id
    end
  end

  describe "mutation_fingerprint/2" do
    test "frames typed values and distinguishes sampled fact sets" do
      facts = %{
        "action_id" => "linux.uptime",
        "args" => %{"deep" => [1, 2.5, true, nil]},
        "runner_refs" => ["web-01~aaa", "web-02~bbb"]
      }

      fingerprint = MCPOperations.mutation_fingerprint("run_action", facts)

      assert fingerprint =~ ~r/\A[0-9a-f]{64}\z/
      assert MCPOperations.mutation_fingerprint("run_action", facts) == fingerprint
      refute MCPOperations.mutation_fingerprint("execute_runbook", facts) == fingerprint

      # Key order never changes the identity, but any changed value does.
      reordered = %{
        "runner_refs" => ["web-01~aaa", "web-02~bbb"],
        "args" => %{"deep" => [1, 2.5, true, nil]},
        "action_id" => "linux.uptime"
      }

      assert MCPOperations.mutation_fingerprint("run_action", reordered) == fingerprint

      distinct = [
        %{facts | "action_id" => "linux.reboot"},
        %{facts | "args" => %{"deep" => [1, 2.5, true]}},
        %{facts | "args" => %{"deep" => [1, 2.5, false, nil]}},
        %{facts | "runner_refs" => ["web-02~bbb", "web-01~aaa"]},
        Map.delete(facts, "args"),
        # Framing: a split that would concatenate to the same bytes unframed.
        %{facts | "action_id" => "linux.upti", "args" => %{"deep" => "me"}}
      ]

      fingerprints = Enum.map(distinct, &MCPOperations.mutation_fingerprint("run_action", &1))

      assert length(Enum.uniq([fingerprint | fingerprints])) == length(distinct) + 1
    end
  end

  describe "fetch_recovery/2" do
    test "survives key rotation but hides other lineages and accounts", %{
      account: account,
      key_subject: key_subject,
      owner_subject: owner_subject
    } do
      operation = reserve!(action_operation_attrs(), key_subject)

      assert {:ok, fetched} = MCPOperations.fetch_recovery(@operation_id, key_subject)
      assert fetched.id == operation.id

      assert {:ok, _raw, successor} = ApiKeys.rotate_api_key(key_subject.actor, owner_subject)
      successor_subject = Auth.Subject.for_api_key(successor, account)

      assert {:ok, rotated} = MCPOperations.fetch_recovery(@operation_id, successor_subject)
      assert rotated.id == operation.id

      {:ok, _raw, other_key} = ApiKeys.create_key(%{name: "Other MCP"}, owner_subject)
      other_lineage_subject = Auth.Subject.for_api_key(other_key, account)

      assert MCPOperations.fetch_recovery(@operation_id, other_lineage_subject) ==
               {:error, :not_found}

      other_account = Fixtures.Accounts.create_account()

      other_membership =
        Fixtures.Memberships.create_membership(
          account_id: other_account.id,
          role: "owner"
        )

      other_owner = Fixtures.Subjects.subject_for(other_membership)
      {:ok, _raw, foreign_key} = ApiKeys.create_key(%{name: "Foreign MCP"}, other_owner)
      foreign_subject = Auth.Subject.for_api_key(foreign_key, other_account)

      assert MCPOperations.fetch_recovery(@operation_id, foreign_subject) == {:error, :not_found}
    end

    test "requires the view permission", %{owner_subject: owner_subject} do
      assert MCPOperations.fetch_recovery(@operation_id, owner_subject) == {:error, :unauthorized}
    end
  end

  describe "record_answered_inputs/3" do
    @key_a "approval-0190b2a0-0000-7000-8000-000000000001"
    @key_b "approval-0190b2a0-0000-7000-8000-000000000002"

    test "accumulates answered keys without duplicates", %{key_subject: key_subject} do
      operation = reserve!(action_operation_attrs(), key_subject)
      assert operation.answered_input_keys == []

      assert {:ok, first} = MCPOperations.record_answered_inputs(operation, [@key_a], key_subject)
      assert first.answered_input_keys == [@key_a]

      assert {:ok, second} =
               MCPOperations.record_answered_inputs(operation, [@key_a, @key_b], key_subject)

      assert second.answered_input_keys == [@key_a, @key_b]
    end

    test "rejects malformed keys and non-action operations", %{key_subject: key_subject} do
      operation = reserve!(action_operation_attrs(), key_subject)

      assert {:error, %Ecto.Changeset{} = changeset} =
               MCPOperations.record_answered_inputs(operation, ["approval-x"], key_subject)

      assert errors_on(changeset) == %{answered_input_keys: ["contains a malformed input key"]}

      draft =
        draft_operation_attrs()
        |> Map.put(:operation_id, "op_724NN9NMDZ1T76NARWCKM5A0D7")
        |> reserve!(key_subject)

      assert {:error, %Ecto.Changeset{} = changeset} =
               MCPOperations.record_answered_inputs(draft, [@key_a], key_subject)

      assert errors_on(changeset) == %{answered_input_keys: ["requires an action operation"]}
    end

    test "hides other lineages and accounts and refuses a person", %{
      account: account,
      key_subject: key_subject,
      owner_subject: owner_subject
    } do
      operation = reserve!(action_operation_attrs(), key_subject)

      {:ok, _raw, other_key} = ApiKeys.create_key(%{name: "Other MCP"}, owner_subject)
      other_lineage_subject = Auth.Subject.for_api_key(other_key, account)

      assert MCPOperations.record_answered_inputs(operation, [@key_a], other_lineage_subject) ==
               {:error, :not_found}

      other_account = Fixtures.Accounts.create_account()

      other_owner =
        Fixtures.Memberships.create_membership(account_id: other_account.id, role: "owner")
        |> Fixtures.Subjects.subject_for()

      {:ok, _raw, foreign_key} = ApiKeys.create_key(%{name: "Foreign MCP"}, other_owner)
      foreign_subject = Auth.Subject.for_api_key(foreign_key, other_account)

      assert MCPOperations.record_answered_inputs(operation, [@key_a], foreign_subject) ==
               {:error, :not_found}

      assert MCPOperations.record_answered_inputs(operation, [@key_a], owner_subject) ==
               {:error, :unauthorized}

      assert Repo.reload!(operation).answered_input_keys == []
    end
  end

  describe "replay_window_s/0" do
    test "is the age past which the retention sweep prunes an operation", %{
      key_subject: key_subject
    } do
      window_s = MCPOperations.replay_window_s()
      assert window_s == 24 * 3_600

      inside = reserve!(action_operation_attrs(), key_subject)

      outside =
        action_operation_attrs()
        |> Map.put(:operation_id, "op_724NN9NMDZ1T76NARWCKM5A0D7")
        |> reserve!(key_subject)

      now = DateTime.utc_now()
      backdate!(inside, DateTime.add(now, -(window_s - 60), :second))
      backdate!(outside, DateTime.add(now, -(window_s + 60), :second))

      assert MCPOperations.Jobs.ReplayRetention.execute([]) == :ok

      assert Repo.reload(inside)
      refute Repo.reload(outside)
    end
  end

  describe "resource_id/3" do
    test "is stable within one lineage and distinct across tools and lineages", %{
      account: account,
      key_subject: key_subject,
      owner_subject: owner_subject
    } do
      draft_id =
        MCPOperations.resource_id(@operation_id, :create_runbook_draft, key_subject)

      assert Ecto.UUID.cast(draft_id) == {:ok, draft_id}

      assert MCPOperations.resource_id(
               @operation_id,
               :create_runbook_draft,
               key_subject
             ) == draft_id

      refute MCPOperations.resource_id(@operation_id, :execute_runbook, key_subject) == draft_id

      {:ok, _raw, successor} = ApiKeys.rotate_api_key(key_subject.actor, owner_subject)
      successor_subject = Auth.Subject.for_api_key(successor, account)

      assert MCPOperations.resource_id(
               @operation_id,
               :create_runbook_draft,
               successor_subject
             ) == draft_id

      {:ok, _raw, other_key} = ApiKeys.create_key(%{name: "Other MCP"}, owner_subject)
      other_subject = Auth.Subject.for_api_key(other_key, account)

      refute MCPOperations.resource_id(
               @operation_id,
               :create_runbook_draft,
               other_subject
             ) == draft_id
    end

    test "separates draft revisions from the shared runbook execution resource", %{
      key_subject: key_subject
    } do
      revision = MCPOperations.resource_id(@operation_id, :update_runbook_draft, key_subject)
      execution = MCPOperations.resource_id(@operation_id, :execute_runbook, key_subject)

      assert Ecto.UUID.cast(revision) == {:ok, revision}
      assert Ecto.UUID.cast(execution) == {:ok, execution}

      assert MCPOperations.resource_id(@operation_id, :update_runbook_draft, key_subject) ==
               revision

      peers = [
        revision,
        MCPOperations.resource_id(@operation_id, :create_runbook_draft, key_subject),
        execution
      ]

      assert length(Enum.uniq(peers)) == 3
    end
  end

  defp action_operation_attrs do
    %{
      operation_id: @operation_id,
      tool: :run_action,
      fingerprint: @fingerprint,
      action_id: "linux.uptime",
      pack_ref: @pack_ref
    }
  end

  defp draft_operation_attrs do
    %{
      operation_id: @operation_id,
      tool: :create_runbook_draft,
      fingerprint: @fingerprint,
      resource_id: Ecto.UUID.generate(),
      resource_ref: "draft"
    }
  end

  defp reserve!(attrs, subject) do
    {:ok, multi} = MCPOperations.reserve_in_multi(Multi.new(), attrs, subject)
    {:ok, %{mcp_operation: %{operation: operation}}} = Repo.commit_multi(multi)
    operation
  end

  defp backdate!(operation, inserted_at) do
    operation |> Ecto.Changeset.change(inserted_at: inserted_at) |> Repo.update!()
  end

  defp assert_operation_conflict(attrs, subject) do
    assert {:ok, multi} = MCPOperations.reserve_in_multi(Multi.new(), attrs, subject)
    assert Repo.commit_multi(multi) == {:error, :operation_conflict}
  end
end
