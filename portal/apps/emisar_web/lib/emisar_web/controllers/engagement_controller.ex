defmodule EmisarWeb.EngagementController do
  @moduledoc "Accept a small same-origin batch of public page interactions."
  use EmisarWeb, :controller
  alias Emisar.Marketing
  alias EmisarWeb.{Analytics, Engagement, MarketingAttribution, Plugs}

  plug EmisarWeb.Plugs.RateLimit,
    bucket: "public_engagement",
    limit: 60,
    window_ms: 60_000,
    by: :ip

  def create(%{query_string: ""} = conn, %{"page" => token, "events" => events} = params)
      when map_size(params) == 2 do
    with true <- Emisar.Analytics.enabled?() and Plugs.Analytics.browser_request?(conn),
         ["application/json" <> _] <- get_req_header(conn, "content-type"),
         {:ok, page, batch} <- Engagement.parse(conn, token, events) do
      Analytics.track_engagement(conn, page, batch)
      Marketing.public_page_events(page, batch, MarketingAttribution.stored(conn))
      send_resp(conn, 204, "")
    else
      false -> send_resp(conn, 204, "")
      _invalid -> send_resp(conn, 400, "")
    end
  end

  def create(conn, _params), do: send_resp(conn, 400, "")
end
