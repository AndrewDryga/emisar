defmodule Emisar.Runbooks.Runbook.ChangesetTest do
  use ExUnit.Case, async: true
  import Emisar.DataCase, only: [errors_on: 1]
  alias Emisar.Runbooks
  alias Emisar.Runbooks.Runbook

  defp base_attrs(extra) do
    Map.merge(
      %{
        slug: "inspect-fleet",
        title: "Inspect fleet",
        description: "Confirm the fleet is ready.",
        draft_definition: valid_definition()
      },
      extra
    )
  end

  defp create(extra) do
    Runbook.Changeset.create(Ecto.UUID.generate(), Ecto.UUID.generate(), base_attrs(extra))
  end

  describe "create/3 metadata byte ceilings" do
    test "accepts combining characters inside both the grapheme and byte ceilings" do
      attrs = %{
        title: String.duplicate("e\u0301", 80),
        description: String.duplicate("e\u0301", 2_500)
      }

      assert Runbook.Changeset.form(attrs).valid?
      assert create(attrs).valid?
    end

    test "rejects a description inside the character limit but past the byte ceiling" do
      # 4,000 CJK characters sit under the 4,096-character limit and still weigh
      # 12,000 bytes. The character limit alone let this overflow the MCP
      # projection budget, which is measured in bytes.
      description = String.duplicate("設", 4_000)
      assert length(String.graphemes(description)) < 4_096
      assert byte_size(description) > Runbooks.metadata_limit!(:description_bytes)

      changeset = create(%{description: description})

      refute changeset.valid?

      assert "should be at most #{Runbooks.metadata_limit!(:description_bytes)} byte(s)" in errors_on(
               changeset
             ).description
    end

    test "rejects a title inside the character limit but past the byte ceiling" do
      # One family emoji is a single grapheme carrying 25 bytes, so 80 of them
      # satisfy an 80-character title and still weigh 2,000 bytes.
      title = String.duplicate("👨‍👩‍👧‍👦", 80)
      assert length(String.graphemes(title)) == 80
      assert byte_size(title) > Runbooks.metadata_limit!(:title_bytes)

      changeset = create(%{title: title})

      refute changeset.valid?

      assert "should be at most #{Runbooks.metadata_limit!(:title_bytes)} byte(s)" in errors_on(
               changeset
             ).title
    end

    test "still rejects a title past the character limit" do
      changeset = create(%{title: String.duplicate("a", 81)})

      refute changeset.valid?
      assert "should be at most 80 character(s)" in errors_on(changeset).title
    end
  end

  describe "create/3" do
    test "takes the caller's id, which the MCP path derives from its operation" do
      id = Ecto.UUID.generate()

      assert create(%{id: id}).changes.id == id
    end

    test "derives a valid slug from a digit-leading or non-Latin title left without one" do
      for {title, slug} <- [
            {"2FA reset", "rb-2fa-reset"},
            {"Перезапуск nginx", "nginx"},
            {"Перезапуск", "runbook"}
          ] do
        changeset = create(%{title: title, slug: ""})

        assert changeset.valid?, "#{title}: #{inspect(errors_on(changeset))}"
        assert changeset.changes.slug == slug
      end
    end
  end

  describe "draft/2" do
    test "ignores an id, so no save can rewrite the runbook it edits" do
      runbook = %Runbook{id: Ecto.UUID.generate(), title: "Inspect fleet", slug: "inspect-fleet"}
      changeset = Runbook.Changeset.draft(runbook, %{id: Ecto.UUID.generate(), title: "Renamed"})

      assert changeset.changes == %{name: "Renamed", title: "Renamed"}
    end
  end

  defp valid_definition do
    %{
      "schema_version" => 1,
      "context_markdown" => "Inspect before changing anything.",
      "inputs" => [],
      "stages" => [
        %{
          "id" => "inspect",
          "title" => "Inspect",
          "mode" => "sequential",
          "steps" => [
            %{
              "id" => "observe",
              "pack" => %{"id" => "linux-core"},
              "action" => "linux.uptime",
              "targets" => %{"selection" => "all", "refs" => ["group:edge"]},
              "args" => %{},
              "outputs" => [],
              "success" => [],
              "wait" => nil
            }
          ]
        }
      ]
    }
  end
end
