defmodule Emisar.Repo.Migrations.AddMCPOperationAnsweredInputKeys do
  use Ecto.Migration

  # A task-augmented `run_action` asks the client to open the console approval
  # page through a keyed input request. The MCP tasks extension forbids
  # reissuing a key the client already answered, so the operation records the
  # keys it has received answers for. The list is bounded by the operation's
  # own approval requests.
  def change do
    alter table(:mcp_operations) do
      add :answered_input_keys, {:array, :text}, null: false, default: []
    end
  end
end
