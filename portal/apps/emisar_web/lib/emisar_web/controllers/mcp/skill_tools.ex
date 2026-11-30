defmodule EmisarWeb.MCP.SkillTools do
  @moduledoc """
  The `io.modelcontextprotocol/skills` extension: the server ships the public
  customer skills that describe working through this MCP connection, so a
  connected client loads the copy that matches the server instead of a local
  install that can drift.

  Each served skill is the exact `skills/<name>/SKILL.md` from the repository,
  embedded at compile time. A skill is one file, addressed as
  `skill://<name>/SKILL.md` and read with `resources/read`. Its frontmatter
  must be exactly a plain one-line `name` and `description`, served verbatim;
  anything else fails compilation, and CI selects the Portal suite whenever a
  served skill changes.
  """

  @extension "io.modelcontextprotocol/skills"
  @mime_type "text/markdown"
  # Skills change only with a deploy; an hour's client cache is safe.
  # "private" because they ride authenticated requests.
  @cache_fields %{ttlMs: 3_600_000, cacheScope: "private"}

  # Path relative to this file: portal/apps/emisar_web/lib/emisar_web/controllers/mcp/
  # → seven "..": mcp, controllers, emisar_web, lib, emisar_web, apps, portal.
  # The image build copies the served skills to the same relative place.
  @skills_root Path.expand("../../../../../../../skills", __DIR__)
  @served ~w(respond-to-production-incidents)

  skills =
    for name <- @served do
      path = Path.join([@skills_root, name, "SKILL.md"])
      @external_resource path
      body = File.read!(path)

      frontmatter =
        case Regex.run(~r/\A---\n(.*?)\n---\n/s, body) do
          [_, block] ->
            block
            |> String.split("\n")
            |> Map.new(fn line ->
              case String.split(line, ": ", parts: 2) do
                [key, <<first, _::binary>> = value] when first not in ~c(\'"|>) ->
                  {key, value}

                _other ->
                  raise "#{path} frontmatter line must be a plain `key: value`: #{inspect(line)}"
              end
            end)

          nil ->
            raise "#{path} must start with YAML frontmatter"
        end

      unless Map.keys(frontmatter) |> Enum.sort() == ["description", "name"] and
               frontmatter["name"] == name do
        raise "#{path} frontmatter must hold exactly its own name and a description"
      end

      uri = "skill://#{name}/SKILL.md"

      %{
        uri: uri,
        name: name,
        body: body,
        frontmatter: frontmatter,
        resources: [
          %{
            uri: uri,
            digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, body), case: :lower),
            size: byte_size(body)
          }
        ]
      }
    end

  @skills skills
  @by_uri Map.new(skills, &{&1.uri, &1})

  @doc "The extension identifier this module implements."
  def extension, do: @extension

  @doc "Answers `skills/list` with every served skill."
  def list(_params), do: {:ok, Map.put(@cache_fields, :skills, Enum.map(@skills, &entry/1))}

  @doc "Answers `skills/get` for one skill's `SKILL.md` URI."
  def get(%{"uri" => uri}) when is_map_key(@by_uri, uri),
    do: {:ok, Map.put(@cache_fields, :skill, entry(@by_uri[uri]))}

  def get(_params), do: unknown_uri()

  @doc "Answers `resources/list` with each served skill file."
  def list_resources(_params) do
    resources =
      for skill <- @skills do
        %{
          uri: skill.uri,
          name: "#{skill.name}/SKILL.md",
          description: skill.frontmatter["description"],
          mimeType: @mime_type,
          size: byte_size(skill.body)
        }
      end

    {:ok, Map.put(@cache_fields, :resources, resources)}
  end

  @doc "Answers `resources/templates/list`; skills use no templates."
  def list_resource_templates(_params), do: {:ok, %{resourceTemplates: []}}

  @doc "Answers `resources/read` for a served skill file."
  def read(%{"uri" => uri}) when is_map_key(@by_uri, uri) do
    skill = @by_uri[uri]
    contents = [%{uri: uri, mimeType: @mime_type, text: skill.body}]
    {:ok, Map.put(@cache_fields, :contents, contents)}
  end

  def read(_params), do: unknown_uri()

  defp entry(skill), do: Map.take(skill, [:uri, :frontmatter, :resources])

  defp unknown_uri, do: {:error, -32_602, "Unknown skill or resource URI"}
end
