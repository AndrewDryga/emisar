defmodule EmisarWeb.MCP.SkillTools do
  @moduledoc """
  Serves the global incident workflow and the exact skills pinned to the
  caller's executable packs. A URI identifies a file, never authorization.
  Both discovery and reads resolve current eligibility through the catalog.
  """

  alias Emisar.Catalog
  alias EmisarWeb.MCP.CatalogCursor

  @page_size 15
  @dynamic %{ttlMs: 0, cacheScope: "private"}
  @extension "io.modelcontextprotocol/skills"
  @mime_type "text/markdown"
  # Global files change only with a deploy.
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
        frontmatter: frontmatter
      }
    end

  @skills skills
  @by_uri Map.new(skills, &{&1.uri, &1})

  @doc "The extension identifier this module implements."
  def extension, do: @extension

  @doc "Skill files for one already-scoped pack. Never accept paths from clients."
  def pack_files(%{availability: "executable", pack_ref: ref, skills: [_ | _] = skills}) do
    prefix = "skill://packs/" <> Base.url_encode64(ref, padding: false)

    for %{"name" => name, "description" => desc, "body" => body} <- skills do
      %{
        uri: "#{prefix}/#{name}/SKILL.md",
        name: name,
        body: body,
        frontmatter: %{"name" => name, "description" => desc}
      }
    end
  end

  def pack_files(_pack), do: []

  def list(conn, params), do: page(conn, params, "skills/list", :skills, &entry/1)

  def list_resources(conn, params),
    do: page(conn, params, "resources/list", :resources, &resource/1)

  def list_resource_templates(_params), do: {:ok, %{resourceTemplates: []}}

  def get(conn, params) do
    with {:ok, skill, fields} <- resolve(conn, params) do
      {:ok, Map.put(fields, :skill, entry(skill))}
    end
  end

  def read(conn, params) do
    with {:ok, skill, fields} <- resolve(conn, params) do
      contents = [%{uri: skill.uri, mimeType: @mime_type, text: skill.body}]
      {:ok, Map.put(fields, :contents, contents)}
    end
  end

  defp resolve(_conn, %{"uri" => uri}) when is_map_key(@by_uri, uri),
    do: {:ok, @by_uri[uri], @cache_fields}

  defp resolve(conn, %{"uri" => "skill://packs/" <> rest = uri}) when byte_size(uri) <= 448 do
    with [encoded, _name, "SKILL.md"] <- String.split(rest, "/", parts: 3),
         {:ok, ref} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{packs: [%{pack_ref: ^ref} = pack]}} <-
           Catalog.model_catalog(conn.assigns.current_subject, pack_refs: [ref]),
         %{} = skill <- Enum.find(pack_files(pack), &(&1.uri == uri)) do
      {:ok, skill, @dynamic}
    else
      _ -> unknown_uri()
    end
  end

  defp resolve(_conn, _params), do: unknown_uri()

  defp page(conn, params, method, key, render) do
    subject = conn.assigns.current_subject

    with {:ok, inventory} <- Catalog.model_inventory(subject, skills_only: true),
         scope = CatalogCursor.scope(conn, inventory),
         {:ok, after_key} <- CatalogCursor.decode(params["cursor"], method, scope, %{}),
         {:ok, rows} <- collect(subject, inventory.packs, after_key) do
      {page, rest} = Enum.split(rows, @page_size)
      result = Map.put(@dynamic, key, Enum.map(page, fn {_, file} -> render.(file) end))

      if rest == [] do
        {:ok, result}
      else
        {last, _} = List.last(page)
        {:ok, Map.put(result, :nextCursor, CatalogCursor.encode(method, scope, %{}, last))}
      end
    else
      {:error, :unauthorized} when not is_map_key(params, "cursor") ->
        {:ok, Map.put(@dynamic, key, Enum.map(@skills, render))}

      _ ->
        {:error, -32_602, "Invalid skill cursor"}
    end
  end

  # Headers select possible deployments only. Hydrate bounded groups until
  # one file past the page and resume within a pack when the page cuts it.
  defp collect(subject, headers, after_key) do
    initial = if after_key, do: [], else: Enum.map(@skills, &{"", &1})
    after_ref = after_key && hd(String.split(after_key, "\0", parts: 2))

    headers
    |> Enum.drop_while(&(after_ref != nil and &1.pack_ref < after_ref))
    |> Enum.chunk_every(@page_size)
    |> Enum.reduce_while({:ok, initial}, fn chunk, {:ok, rows} ->
      case Catalog.model_catalog(subject, pack_refs: Enum.map(chunk, & &1.pack_ref)) do
        {:ok, snapshot} ->
          files =
            for pack <- snapshot.packs,
                file <- pack_files(pack),
                key = pack.pack_ref <> "\0" <> file.name,
                is_nil(after_key) or key > after_key,
                do: {key, file}

          rows = rows ++ Enum.sort_by(files, &elem(&1, 0))
          if length(rows) > @page_size, do: {:halt, {:ok, rows}}, else: {:cont, {:ok, rows}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp entry(skill) do
    digest = "sha256:" <> Emisar.Crypto.hash_hex(skill.body)
    resource = %{uri: skill.uri, digest: digest, size: byte_size(skill.body)}
    %{uri: skill.uri, frontmatter: skill.frontmatter, resources: [resource]}
  end

  defp resource(skill) do
    %{
      uri: skill.uri,
      name: "#{skill.name}/SKILL.md",
      description: skill.frontmatter["description"],
      mimeType: @mime_type,
      size: byte_size(skill.body)
    }
  end

  defp unknown_uri, do: {:error, -32_602, "Unknown skill or resource URI"}
end
