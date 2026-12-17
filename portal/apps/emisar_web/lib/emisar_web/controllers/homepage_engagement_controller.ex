defmodule EmisarWeb.HomepageEngagementController do
  @moduledoc "Anonymous, CSRF-protected homepage milestones for a paid landing session."
  use EmisarWeb, :controller
  alias EmisarWeb.{Analytics, MarketingAttribution, Plugs}

  plug EmisarWeb.Plugs.RateLimit,
    bucket: "homepage_engagement",
    limit: 60,
    window_ms: 60_000,
    by: :ip

  @milestones ~w(visible visible_10s scroll_25 scroll_50 scroll_75 scroll_100
                 cta_signup cta_signup_form cta_quickstart cta_demo cta_sales)

  def create(%{query_string: ""} = conn, %{"milestone" => milestone} = params)
      when milestone in @milestones and map_size(params) == 1 do
    with true <- Emisar.Analytics.enabled?(),
         true <- Plugs.Analytics.browser_request?(conn),
         %{} = campaign <- MarketingAttribution.homepage_campaign(conn) do
      Analytics.track_homepage_engagement(conn, milestone, campaign)
    end

    send_resp(conn, 204, "")
  end

  def create(conn, _params), do: send_resp(conn, 400, "")
end
