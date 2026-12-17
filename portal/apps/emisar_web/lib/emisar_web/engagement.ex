defmodule EmisarWeb.Engagement do
  @moduledoc """
  Public page measurement. Sign the rendered page against its masked CSRF token.
  Only the server supplies the page, revision, campaign, variant and identity.
  """
  import Plug.Conn
  alias Emisar.{Catalog, Crypto}
  alias EmisarWeb.{Endpoint, MarketingAttribution, MarketingController, Router}

  @salt "public engagement page"
  @sections ~w(page navigation footer hero overview problem mechanism incident-demo
               comparison use-cases zero-trust get-started pricing faq final-cta
               adoption compare components policy request trust-boundary approvals
               data-handling controls disclosure registration create-account install-runner
               watch-connect first-action connect-llm workflow)
  @elements ~w(section link cta start_free quickstart free team sales demo registration signup_email subscribe)
  @destinations ~w(internal external anchor github booking email sales team console)
  @templates Path.wildcard(Path.join(__DIR__, "controllers/marketing_html/**/*.html.heex")) ++
               [Path.join(__DIR__, "live/user_sign_up_live.ex")]
  @shared_sources ~w(controllers/marketing_html.ex components/marketing_components.ex components/docs_components.ex)
  @shared_revision Enum.map_join(@shared_sources, fn name ->
                     source = Path.join(__DIR__, name)
                     @external_resource source
                     Crypto.hash_hex(File.read!(source))
                   end)
  @revisions Map.new(@templates, fn file ->
               @external_resource file
               revision =
                 binary_part(Crypto.hash_hex(@shared_revision <> File.read!(file)), 0, 12)

               {Path.basename(file, ".html.heex"), revision}
             end)

  @doc "Enable measurement only on public marketing pages and the initial registration form."
  def prepare(conn) do
    path = conn.request_path

    case public_template(path) do
      nil ->
        conn

      template ->
        conn = MarketingAttribution.capture_entry(conn, path)
        revision = Map.get(@revisions, template, "public")
        page = %{"path" => path, "page_revision" => revision}
        variant = MarketingAttribution.stored_campaign(conn)["variant"]
        csrf = Plug.CSRFProtection.get_csrf_token()
        token = Phoenix.Token.sign(Endpoint, @salt, {page, variant, Crypto.hash(csrf)})

        conn
        |> assign(:engagement_page, page)
        |> assign(:engagement_token, token)
        |> assign(:demo_first, path == "/" and variant == "demo_first")
    end
  end

  defp public_template("/sign_up"), do: "user_sign_up_live.ex"
  defp public_template("/changelog.xml"), do: nil

  defp public_template("/packs/" <> id) do
    if Catalog.get_published_pack(id), do: "pack_detail"
  end

  defp public_template("/guides/" <> slug = path) do
    if path in MarketingController.guide_paths(), do: String.replace(slug, "-", "_")
  end

  defp public_template(path) when byte_size(path) <= 120 do
    case Phoenix.Router.route_info(Router, "GET", path, "emisar.dev") do
      %{plug: MarketingController, route: ^path, plug_opts: action} -> Atom.to_string(action)
      _ -> nil
    end
  end

  defp public_template(_path), do: nil

  @doc "Validate the whole batch before any event may reach product analytics."
  def parse(conn, token, events)
      when is_binary(token) and byte_size(token) <= 1024 and
             is_list(events) and length(events) in 1..16 do
    variant = MarketingAttribution.stored_campaign(conn)["variant"]

    with [csrf] <- get_req_header(conn, "x-csrf-token"),
         {:ok, {page, ^variant, digest}} <-
           Phoenix.Token.verify(Endpoint, @salt, token, max_age: 7200),
         true <- digest == Crypto.hash(csrf),
         true <- Enum.all?(events, &valid?/1) do
      batch = Enum.map(events, &Map.pop!(&1, "event"))
      {:ok, page, batch}
    else
      _ -> :error
    end
  end

  def parse(_conn, _token, _events), do: :error

  defp valid?(%{"event" => "page_visible"} = e), do: map_size(e) == 1

  defp valid?(%{"event" => "page_engaged", "seconds" => s} = e),
    do: map_size(e) == 2 and s in [10, 30, 60]

  defp valid?(%{"event" => name, "section" => section, "element" => element} = e)
       when name in ["element_viewed", "element_engaged", "link_clicked"] and
              section in @sections and element in @elements do
    case Map.pop(e, "destination") do
      {nil, _} -> map_size(e) == 3 and name != "link_clicked"
      {value, rest} -> map_size(rest) == 3 and destination?(value)
    end
  end

  defp valid?(%{"event" => "element_time", "section" => section, "seconds" => s} = e),
    do: map_size(e) == 3 and section in @sections and s in 1..3600

  defp valid?(%{"event" => name, "section" => section, "position" => pos} = e)
       when name in ["faq_opened", "code_copied"],
       do: map_size(e) == 3 and section in @sections and pos in 1..500

  defp valid?(%{"event" => name, "form" => form, "section" => section} = e)
       when name in ["form_started", "form_submitted"] do
    map_size(e) == 3 and
      {form, section} in [
        {"registration", "registration"},
        {"signup_email", "final-cta"},
        {"subscribe", "footer"}
      ]
  end

  defp valid?(%{"event" => "demo_interacted", "control" => control} = e),
    do: map_size(e) == 2 and control in ["llm", "server", "replay"]

  defp valid?(_), do: false

  defp destination?(value) when value in @destinations, do: true

  defp destination?(value) when is_binary(value) and byte_size(value) <= 120 do
    Regex.match?(~r{\A/[a-z0-9_/-]*\z}, value) and public_template(value) != nil
  end

  defp destination?(_), do: false
end
