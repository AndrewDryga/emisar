defmodule EmisarWeb.Plugs.Analytics do
  @moduledoc """
  Server-side funnel pageview tracking. On an eligible browser GET it fires a
  `page_viewed` once the response is known to be a 200 HTML render. A bounded
  first-touch traffic attribution rides the existing encrypted session; the
  anonymous id remains a cookieless weekly hash (see `EmisarWeb.Analytics`). No-op for
  non-GET requests and `/app/*` — console pageviews come from the LiveView
  `:track_pageviews` on_mount hook instead (console navigation is over the
  websocket, so there's no controller request for this plug to see).
  """

  @behaviour Plug

  import Plug.Conn
  alias EmisarWeb.{Analytics, MarketingAttribution}

  @browser_signatures ["mozilla/", "applewebkit/"]
  @automation_signatures [
    "bot",
    "crawler",
    "spider",
    "preview",
    "unfurl",
    "headless",
    "lighthouse",
    "monitor",
    "uptime",
    "healthcheck",
    "health-check",
    "probe",
    "checker",
    "facebookexternalhit",
    "whatsapp",
    "skypeuripreview",
    "googlehc",
    "curl/",
    "wget/",
    "go-http-client/",
    "python-requests/",
    "postmanruntime/"
  ]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn = MarketingAttribution.enforce_privacy_signal(conn)

    if browser_page?(conn) do
      conn = MarketingAttribution.capture(conn)

      if Emisar.Analytics.enabled?() do
        conn
        |> assign_homepage_campaign()
        |> register_before_send(&track_if_rendered/1)
      else
        conn
      end
    else
      conn
    end
  end

  defp assign_homepage_campaign(%{request_path: "/"} = conn) do
    assign(conn, :homepage_campaign, MarketingAttribution.homepage_campaign(conn))
  end

  defp assign_homepage_campaign(conn), do: conn

  defp track_if_rendered(conn) do
    if conn.status == 200 and html?(conn), do: Analytics.track_pageview(conn)
    conn
  end

  defp browser_page?(conn) do
    conn.method == "GET" and not console_path?(conn) and
      browser_request?(conn)
  end

  defp console_path?(%{path_info: ["app" | _]}), do: true
  defp console_path?(_conn), do: false

  @doc "Use the same browser and automation filter for pageviews and engagement."
  def browser_request?(conn) do
    conn
    |> get_req_header("user-agent")
    |> List.first()
    |> browser_user_agent?()
  end

  defp browser_user_agent?(user_agent) when is_binary(user_agent) do
    user_agent = String.downcase(user_agent)

    Enum.any?(@browser_signatures, &String.contains?(user_agent, &1)) and
      not Enum.any?(@automation_signatures, &String.contains?(user_agent, &1))
  end

  defp browser_user_agent?(_user_agent), do: false

  defp html?(conn) do
    case get_resp_header(conn, "content-type") do
      [content_type | _] -> String.contains?(content_type, "text/html")
      _ -> false
    end
  end
end
