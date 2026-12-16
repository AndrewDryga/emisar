defmodule Emisar.Catalog.PackSkill do
  @moduledoc """
  Validates the exact skill files shipped with a published pack. Metadata must
  match the file byte for byte. A runner can advertise a hash, never instructions.
  Keep these limits in sync with the runner's pack loader.
  """
  alias Emisar.SafeText

  @slug ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/

  @non_plain ~r/\A(?:[\x22\x27|>!#%&*\[\]{},@`]|[-?:](?: |\z))| #|:(?: |\z)/

  @spec valid_set?(term()) :: boolean()
  def valid_set?(skills) when is_list(skills) and length(skills) <= 8 do
    Enum.all?(skills, &valid?/1) and Enum.uniq_by(skills, & &1["name"]) == skills
  end

  def valid_set?(_), do: false

  defp valid?(%{"name" => name, "description" => description, "body" => body} = skill)
       when map_size(skill) == 3 and byte_size(name) in 1..64 and
              byte_size(description) in 1..1_024 and byte_size(body) <= 16_384 do
    header = "---\nname: #{name}\ndescription: #{description}\n---\n"

    Regex.match?(@slug, name) and not SafeText.unsafe?(description) and
      String.trim(description) == description and
      not Regex.match?(@non_plain, description) and
      not SafeText.unsafe_multiline?(body) and not String.contains?(body, "\r") and
      String.starts_with?(body, header) and
      String.trim(String.replace_prefix(body, header, "")) != ""
  end

  defp valid?(_), do: false
end
