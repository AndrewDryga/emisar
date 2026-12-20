defmodule EmisarWeb.AnalyticsTest do
  # async: false — flips the global `:mixpanel_enabled` app env.
  use EmisarWeb.ConnCase, async: false

  @browser_user_agent "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " <>
                        "AppleWebKit/537.36 (KHTML, like Gecko) " <>
                        "Chrome/126.0.0.0 Safari/537.36"

  setup %{conn: conn} do
    Emisar.Config.put_override(:emisar, :mixpanel_enabled, true)
    Emisar.Config.put_override(:emisar, :analytics_test_pid, self())

    {:ok, conn: put_req_header(conn, "user-agent", @browser_user_agent)}
  end

  describe "public engagement" do
    @landing "/?utm_source=x&utm_medium=paid_social&utm_campaign=launch&utm_content=one&experiment=demo-first"
    @visible %{"event" => "page_visible"}

    defp signal(landing, events, opts \\ []) do
      doc = LazyHTML.from_document(landing.resp_body)
      [csrf] = doc |> LazyHTML.query("meta[name=csrf-token]") |> LazyHTML.attribute("content")

      [page] =
        doc |> LazyHTML.query("meta[name=page-engagement]") |> LazyHTML.attribute("content")

      body = %{"page" => Keyword.get(opts, :token, page), "events" => events}

      request =
        landing
        |> recycle()
        |> put_private(:plug_skip_csrf_protection, false)
        |> put_req_header("user-agent", Keyword.get(opts, :ua, @browser_user_agent))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-csrf-token", Keyword.get(opts, :csrf, csrf))
        |> put_req_header("sec-gpc", Keyword.get(opts, :gpc, "0"))
        |> put_req_header("referer", "https://forged.example/private?secret=private")

      post(request, Keyword.get(opts, :path, ~p"/engagement"), Jason.encode!(body))
    end

    test "X receives each eligible visible milestone once and no registration from a GET",
         %{conn: conn} do
      enable_x_conversions()
      landing = get(conn, @landing <> "&twclid=home-click")
      refute_received {:x_ads_signup, _}
      ten = %{"event" => "page_engaged", "seconds" => 10}
      events = [@visible, @visible, ten, %{ten | "seconds" => 30}, %{ten | "seconds" => 60}]
      assert signal(landing, events).status == 204
      assert_receive {:x_ads_signup, %{event_id: "home", x_click_id: "home-click"} = home}
      assert_receive {:x_ads_signup, %{event_id: "engaged", x_click_id: "home-click"} = engaged}
      refute home.conversion_id == engaged.conversion_id
      assert signal(landing, events).status == 204

      registration =
        landing
        |> recycle()
        |> put_req_header("user-agent", @browser_user_agent)
        |> get("/sign_up")

      refute_received {:x_ads_signup, _}
      assert signal(registration, [@visible, ten]).status == 204
      assert_receive {:x_ads_signup, %{event_id: "registration", x_click_id: "home-click"}}
      refute_receive {:x_ads_signup, _}
    end

    test "X skips opt-outs, automation, unsigned batches, unrelated pages and missing IDs",
         %{conn: conn} do
      enable_x_conversions()
      landing = get(conn, @landing <> "&twclid=private-x")
      assert signal(landing, [@visible], gpc: "1").status == 204
      assert signal(landing, [@visible], ua: "Mozilla/5.0 crawler").status == 204
      assert signal(landing, [@visible], token: "invalid").status == 400
      assert signal(landing, [@visible, %{"event" => "sign_up_completed"}]).status == 400
      assert signal(get(conn, "/pricing?twclid=pricing-click"), [@visible]).status == 204
      assert signal(get(conn, @landing), [@visible]).status == 204
      assert signal(get(conn, "/?utm_source=emisar_qa&twclid=qa-click"), [@visible]).status == 204

      for id <- ["person@example.com", "https://example.com", String.duplicate("a", 256)] do
        invalid = get(conn, "/?utm_source=x&twclid=" <> URI.encode_www_form(id))
        refute Map.has_key?(get_session(invalid, :analytics_campaign_attribution), "twclid")
        assert signal(invalid, [@visible]).status == 204
      end

      refute_receive {:x_ads_signup, _}
    end

    test "public templates and the signup form are opted in across sources", %{conn: conn} do
      for {path, marker} <- [
            {"/", "incident-demo"},
            {"/pricing", "compare"},
            {"/security", "trust-boundary"},
            {"/how-it-works", "components"},
            {"/docs/quickstart", "install-runner"},
            {"/sign_up", "registration_form"},
            {"/packs/postgres", "updates"}
          ] do
        landing = get(conn, path)
        html = html_response(landing, 200)
        assert html =~ ~s(name="page-engagement")
        assert html =~ ~s(id="#{marker}")
        assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => view}]}
        assert view["landing_page"] == path
        assert byte_size(view["page_revision"]) == 12
        refute Map.has_key?(view, "variant")
        assert signal(landing, [@visible]).status == 204
        assert_receive {:mixpanel_track, [%{"event" => "page_visible", "properties" => props}]}
        assert props["path"] == path
        assert props["page_revision"] == view["page_revision"]
        assert props["has_x_click_id"] == false
      end
    end

    test "each batch keeps the initial campaign, page, distinct id and a fresh insert id per event",
         %{conn: conn} do
      landing = get(conn, @landing <> "&twclid=private-click")
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => view}]}
      assert view["has_x_click_id"]
      assert view["variant"] in ["control", "demo_first"]
      assert view["experiment"] == "demo-first"
      refute inspect(view) =~ "private-click"

      actions = [
        @visible,
        %{"event" => "page_engaged", "seconds" => 10},
        %{"event" => "element_viewed", "section" => "pricing", "element" => "section"},
        %{
          "event" => "element_engaged",
          "section" => "pricing",
          "element" => "free",
          "destination" => "/sign_up"
        },
        %{"event" => "element_time", "section" => "pricing", "seconds" => 7},
        %{
          "event" => "link_clicked",
          "section" => "navigation",
          "element" => "start_free",
          "destination" => "/sign_up"
        },
        %{"event" => "demo_interacted", "control" => "replay"},
        %{"event" => "faq_opened", "section" => "faq", "position" => 1},
        %{"event" => "code_copied", "section" => "page", "position" => 2},
        %{"event" => "form_started", "form" => "signup_email", "section" => "final-cta"},
        %{"event" => "form_submitted", "form" => "signup_email", "section" => "final-cta"}
      ]

      assert signal(landing, actions).status == 204
      assert_receive {:mixpanel_track, events}
      assert Enum.map(events, & &1["event"]) == Enum.map(actions, & &1["event"])
      assert length(Enum.uniq_by(events, & &1["properties"]["$insert_id"])) == length(actions)

      for %{"properties" => props} <- events do
        for k <- ~w(distinct_id utm_campaign utm_content variant page_revision has_x_click_id),
            do: assert(props[k] == view[k])

        assert props["$current_url"] == "http://www.example.com/"
        refute inspect(props) =~ "private-click"
        refute inspect(props) =~ "forged.example"
      end

      refute_received {:mixpanel_track, _}
    end

    test "GPC at flush revokes click attribution without losing the campaign", %{conn: conn} do
      landing = get(conn, @landing <> "&twclid=private-click")
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}
      response = signal(landing, [@visible], gpc: "1")
      assert_receive {:mixpanel_track, [%{"properties" => props}]}
      assert props["has_x_click_id"] == false
      assert props["utm_campaign"] == "launch"
      refute Map.has_key?(get_session(response, :analytics_campaign_attribution), "twclid")
    end

    test "ordinary traffic and subsequent tagged visits keep the default layout", %{conn: conn} do
      for url <- [
            "/",
            "/?experiment=demo-first&utm_campaign=test&utm_content=one",
            "/?utm_source=x&utm_medium=paid_social&utm_campaign=test&utm_content=one"
          ] do
        page = get(conn, url)
        assert_receive {:mixpanel_track, [%{"properties" => props}]}
        refute Map.has_key?(props, "variant")
        page |> recycle() |> put_req_header("user-agent", @browser_user_agent) |> get(@landing)
        assert_receive {:mixpanel_track, [%{"properties" => returning}]}
        refute Map.has_key?(returning, "variant")
      end
    end

    test "both arms render the same demo exactly once and persist across navigation", %{
      conn: conn
    } do
      for variant <- ["control", "demo_first"] do
        landing =
          conn
          |> init_test_session(%{marketing_entry: {"/", variant}})
          |> get(@landing <> "&variant=forged")

        assert_receive {:mixpanel_track, [%{"properties" => %{"variant" => ^variant}}]}
        assert [_, _] = String.split(landing.resp_body, ~s(id="incident-demo"))
        {demo, _} = :binary.match(landing.resp_body, ~s(id="incident-demo"))
        {mechanism, _} = :binary.match(landing.resp_body, ~s(id="mechanism"))
        assert demo < mechanism == (variant == "demo_first")

        next =
          landing
          |> recycle()
          |> put_req_header("user-agent", @browser_user_agent)
          |> get("/pricing?utm_campaign=later")

        assert_receive {:mixpanel_track,
                        [
                          %{
                            "properties" => %{
                              "variant" => ^variant,
                              "landing_page" => "/",
                              "utm_campaign" => "launch"
                            }
                          }
                        ]}

        assert signal(next, [@visible]).status == 204

        assert_receive {:mixpanel_track,
                        [%{"properties" => %{"variant" => ^variant, "path" => "/pricing"}}]}
      end
    end

    test "hostile fields, wrong cookies, oversized requests and forged pages never partly emit",
         %{conn: conn} do
      page = get(conn, "/sign_up?email=never-emit@example.com")
      other = get(conn, ~p"/pricing")
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      for bad <- [
            nil,
            [],
            "value",
            %{"event" => "sign_up_completed"},
            Map.put(@visible, "email", "secret"),
            Map.put(@visible, "variant", "forged"),
            %{"event" => "element_time", "section" => "hero", "seconds" => -1},
            %{"event" => "form_started", "form" => "password"},
            %{"event" => "page_engaged", "seconds" => -1},
            %{"event" => "element_viewed", "section" => "secret", "element" => "section"},
            %{
              "event" => "link_clicked",
              "section" => "hero",
              "element" => "cta",
              "destination" => "/accept_invitation/secret"
            },
            %{
              "event" => "link_clicked",
              "section" => "hero",
              "element" => "cta",
              "destination" => "/sign_up?email=secret"
            }
          ] do
        assert signal(page, [@visible, bad]).status == 400
      end

      assert signal(page, []).status == 400
      assert signal(page, List.duplicate(@visible, 17)).status == 400
      assert signal(page, [@visible], path: "/engagement?utm_campaign=forged").status == 400
      assert signal(page, [@visible], token: "fake").status == 400

      [foreign] =
        other.resp_body
        |> LazyHTML.from_document()
        |> LazyHTML.query("meta[name=page-engagement]")
        |> LazyHTML.attribute("content")

      assert signal(page, [@visible], token: foreign).status == 400
      assert_error_sent(403, fn -> signal(page, [@visible], csrf: "bad") end)
      assert_error_sent(413, fn -> signal(page, [String.duplicate("x", 9000)]) end)
      refute_received {:mixpanel_track, _}
    end

    test "disabled analytics, automation and credentials are excluded", %{conn: conn} do
      for path <- ["/sign_in", "/accept_invitation/private-token"] do
        refute get(conn, path).resp_body =~ "page-engagement"
        assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}
      end

      landing = get(conn, ~p"/")
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}
      assert signal(landing, [@visible], ua: "Mozilla/5.0 crawler").status == 204
      Emisar.Config.put_override(:emisar, :mixpanel_enabled, false)
      refute html_response(get(conn, @landing), 200) =~ "page-engagement"
      assert signal(landing, [@visible]).status == 204
      refute_received {:mixpanel_track, _}
    end

    test "repeated unauthenticated submissions are limited by IP", %{conn: conn} do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)
      conn = %{conn | remote_ip: {192, 0, 2, 67}}
      for _ <- 1..60, do: assert(post(conn, ~p"/engagement", %{}).status == 400)
      assert post(conn, ~p"/engagement", %{}).status == 429
      refute_received {:mixpanel_track, _}
    end
  end

  describe "pageview plug" do
    test "a marketing GET fires page_viewed with a cookieless $device: id", %{conn: conn} do
      conn = get(conn, ~p"/pricing")

      # No browser identifier is stored; attribution metadata is written only
      # when a UTM or external referrer exists.
      refute Plug.Conn.get_session(conn, :analytics_device_id)
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["path"] == "/pricing"
      assert props["authenticated"] == false
      # Anonymous distinct_id is the $device:-prefixed weekly hash, so Mixpanel
      # treats it as a mergeable device, not a separate identified user.
      assert "$device:" <> _ = props["distinct_id"]
    end

    test "the same visitor gets a stable id across requests — no cookie needed", %{conn: conn} do
      base = put_req_header(conn, "user-agent", "Mozilla/5.0 (X11; Linux) Firefox/121.0")

      get(base, ~p"/pricing")
      assert_receive {:mixpanel_track, [%{"properties" => %{"distinct_id" => first}}]}
      get(base, ~p"/security")
      assert_receive {:mixpanel_track, [%{"properties" => %{"distinct_id" => second}}]}

      # Same IP + UA (same week) → same weekly hash → countable as one visitor,
      # stitched on login, all without a client-stored identifier.
      assert first == second
      assert "$device:" <> _ = first
    end

    test "events carry geo (ip), UA-derived browser/OS, and the URL", %{conn: conn} do
      ua =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " <>
          "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

      conn |> put_req_header("user-agent", ua) |> get(~p"/pricing")

      assert_receive {:mixpanel_track, [%{"properties" => props}]}
      assert props["ip"]
      assert props["$browser"] == "Chrome"
      assert props["$os"] == "Windows"
      assert props["$current_url"] =~ "/pricing"
    end

    test "credential-bearing paths and referrers are redacted", %{conn: conn} do
      conn
      |> put_req_header(
        "referer",
        "https://emisar.dev/accept_invitation/referrer-secret?source=email"
      )
      |> get("/accept_invitation/request-secret")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["path"] == "/accept_invitation/:token"
      assert props["$current_url"] == "http://www.example.com/accept_invitation/:token"
      assert props["$referrer"] == "https://emisar.dev/accept_invitation/:token"
      assert props["$initial_referrer"] == "https://emisar.dev/"
      assert props["$initial_referring_domain"] == "emisar.dev"
      refute inspect(props) =~ "request-secret"
      refute inspect(props) =~ "referrer-secret"
    end

    test "referrer query strings are never sent", %{conn: conn} do
      conn
      |> put_req_header(
        "referer",
        "https://emisar.dev/sign_in/sso/callback?code=credential&state=handoff"
      )
      |> get(~p"/pricing")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["$referrer"] == "https://emisar.dev/sign_in/sso/callback"
      refute inspect(props) =~ "credential"
      refute inspect(props) =~ "handoff"
    end

    test "first external referrer persists without its path or credentials", %{conn: conn} do
      conn =
        conn
        |> put_req_header(
          "referer",
          "https://partner.example/articles/sandbox?invite=private-token#offer"
        )
        |> get(~p"/pricing")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["$initial_referrer"] == "https://partner.example/"
      assert props["$initial_referring_domain"] == "partner.example"

      stored = get_session(conn, :analytics_campaign_attribution)
      assert stored["$initial_referrer"] == "https://partner.example/"
      assert stored["$initial_referring_domain"] == "partner.example"
      refute inspect(stored) =~ "articles"
      refute inspect(stored) =~ "private-token"

      conn
      |> recycle()
      |> put_req_header("user-agent", @browser_user_agent)
      |> put_req_header("referer", "https://later.example/path?secret=other")
      |> get("/security?utm_source=partner&utm_campaign=launch")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["$initial_referrer"] == "https://partner.example/"
      assert props["$initial_referring_domain"] == "partner.example"
      assert props["utm_source"] == "partner"
      assert props["utm_campaign"] == "launch"
    end

    test "a query string cannot claim the first-touch referrer", %{conn: conn} do
      query =
        URI.encode_query(%{
          "$initial_referrer" => "https://forged.example/",
          "$initial_referring_domain" => "forged.example",
          "utm_source" => "partner"
        })

      conn = get(conn, "/pricing?#{query}")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["utm_source"] == "partner"
      refute Map.has_key?(props, "$initial_referrer")
      refute Map.has_key?(props, "$initial_referring_domain")

      assert get_session(conn, :analytics_campaign_attribution) == %{"utm_source" => "partner"}
    end

    test "first external referrer values are byte-bounded", %{conn: conn} do
      long_host =
        [70, 70, 70, 70]
        |> Enum.map_join(".", &String.duplicate("a", &1))

      conn =
        conn
        |> put_req_header("referer", "https://#{long_host}/private-path")
        |> get(~p"/pricing")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      stored = get_session(conn, :analytics_campaign_attribution)
      assert byte_size(stored["$initial_referrer"]) == 255
      # The whole map keeps to its 512-byte share of the session cookie, so the
      # equally long domain is left out.
      refute Map.has_key?(stored, "$initial_referring_domain")
      refute inspect(stored) =~ "private-path"
    end

    test "a later campaign never evicts the first referrer; it takes only the room left", %{
      conn: conn
    } do
      conn =
        conn
        |> put_req_header("referer", "https://partner.example/")
        |> get(~p"/pricing")

      campaign = String.duplicate("c", 255)

      query =
        URI.encode_query(%{
          "utm_source" => "partner",
          "utm_medium" => "email",
          "utm_campaign" => campaign,
          "utm_content" => String.duplicate("d", 172)
        })

      conn =
        conn
        |> recycle()
        |> put_req_header("user-agent", @browser_user_agent)
        |> get("/security?" <> query)

      conn =
        conn
        |> recycle()
        |> put_req_header("user-agent", @browser_user_agent)
        |> put_req_header("referer", "https://t.co/")
        |> get(~p"/pricing")

      stored = get_session(conn, :analytics_campaign_attribution)
      assert stored["$initial_referrer"] == "https://partner.example/"
      assert stored["$initial_referring_domain"] == "partner.example"
      assert stored["utm_campaign"] == campaign
      refute Map.has_key?(stored, "utm_content")
    end

    test "the stored attribution keeps to its share of the session cookie", %{conn: conn} do
      long = String.duplicate("c", 255)

      query =
        URI.encode_query(%{
          "utm_source" => "partner",
          "utm_medium" => "email",
          "utm_campaign" => long,
          "utm_term" => long,
          "utm_content" => long
        })

      conn = get(conn, "/pricing?" <> query)
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      stored = get_session(conn, :analytics_campaign_attribution)
      assert stored["utm_source"] == "partner"
      assert stored["utm_campaign"] == long
      refute Map.has_key?(stored, "utm_term")
      assert Enum.sum(for {key, value} <- stored, do: byte_size(key) + byte_size(value)) <= 512
    end

    test "same-site and invalid referrers never become an acquisition source", %{conn: conn} do
      for referrer <- [
            "http://www.example.com/pricing?internal=secret",
            "https://example.com/",
            "not a URL",
            "javascript:alert(1)"
          ] do
        conn |> put_req_header("referer", referrer) |> get(~p"/pricing")

        assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
        refute Map.has_key?(props, "$initial_referrer")
        refute Map.has_key?(props, "$initial_referring_domain")
      end
    end

    test "tracks regardless of DNT / GPC (server-side first-party — nothing to opt out of)",
         %{conn: conn} do
      conn |> put_req_header("dnt", "1") |> put_req_header("sec-gpc", "1") |> get(~p"/pricing")
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"} | _]}
    end

    test "first-touch UTM persists across subsequent pageviews", %{conn: conn} do
      conn =
        get(
          conn,
          "/?utm_source=x&utm_medium=paid_social&utm_campaign=launch&utm_term=mcp&utm_content=ad_1"
        )

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["utm_source"] == "x"
      assert props["utm_medium"] == "paid_social"
      assert props["utm_campaign"] == "launch"
      assert props["utm_term"] == "mcp"
      assert props["utm_content"] == "ad_1"

      conn
      |> recycle()
      |> put_req_header("user-agent", @browser_user_agent)
      |> get(~p"/pricing")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["utm_source"] == "x"
      assert props["utm_medium"] == "paid_social"
      assert props["utm_campaign"] == "launch"
      assert props["utm_term"] == "mcp"
      assert props["utm_content"] == "ad_1"
    end

    test "campaign source and medium are normalized while the X click id stays out of Mixpanel",
         %{conn: conn} do
      conn =
        get(
          conn,
          "/?utm_source=X&utm_medium=Paid_Social&utm_campaign=launch&twclid=x-click-123"
        )

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["utm_source"] == "x"
      assert props["utm_medium"] == "paid_social"
      refute Map.has_key?(props, "twclid")

      attribution = EmisarWeb.MarketingAttribution.current(conn)
      assert attribution.campaign["utm_source"] == "x"
      assert attribution.x_click_id == "x-click-123"
    end

    test "Global Privacy Control drops X click attribution but keeps first-party campaign data",
         %{conn: conn} do
      conn =
        conn
        |> put_req_header("sec-gpc", "1")
        |> get("/?utm_source=X&utm_medium=Paid_Social&twclid=private-click")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["utm_source"] == "x"
      assert props["utm_medium"] == "paid_social"
      refute Map.has_key?(props, "twclid")

      attribution = EmisarWeb.MarketingAttribution.current(conn)
      assert attribution.x_click_id == nil
      refute inspect(get_session(conn, :analytics_campaign_attribution)) =~ "private-click"
    end

    test "first-touch UTM is byte-bounded and is not replaced later in the session", %{conn: conn} do
      long_campaign = String.duplicate("界", 100)
      query = URI.encode_query(%{"utm_source" => "first", "utm_campaign" => long_campaign})
      conn = get(conn, "/?#{query}")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      conn
      |> recycle()
      |> put_req_header("user-agent", @browser_user_agent)
      |> get("/pricing?utm_source=second&utm_campaign[bad]=nested")

      assert_receive {:mixpanel_track, [%{"properties" => props}]}
      assert props["utm_source"] == "first"
      assert props["utm_campaign"] == String.duplicate("界", 85)
      assert byte_size(props["utm_campaign"]) == 255
    end

    test "an in-app browser without a Safari token still fires page_viewed", %{conn: conn} do
      user_agent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) " <>
          "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"

      conn |> put_req_header("user-agent", user_agent) |> get(~p"/pricing")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"} | _]}
    end

    test "health probes never fire page_viewed", %{conn: conn} do
      get(conn, ~p"/healthz")
      get(conn, ~p"/readyz")

      refute_receive {:mixpanel_track, [%{"event" => "page_viewed"} | _]}
    end

    test "automated and non-browser fetches do not fire page_viewed", %{conn: conn} do
      user_agents = [
        "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)",
        "Mozilla/5.0 Twitterbot/1.0",
        "Mozilla/5.0 HeadlessChrome/126.0.0.0 Safari/537.36",
        "Mozilla/5.0 GoogleStackdriverMonitoring-UptimeChecks/1.0",
        "Mozilla/5.0 facebookexternalhit/1.1",
        "Mozilla/5.0 WhatsApp/2.23.20",
        "curl/8.5.0"
      ]

      for user_agent <- user_agents do
        conn |> put_req_header("user-agent", user_agent) |> get(~p"/pricing")
      end

      refute_receive {:mixpanel_track, [%{"event" => "page_viewed"} | _]}
    end

    test "a request without a user agent does not fire page_viewed", %{conn: conn} do
      conn |> delete_req_header("user-agent") |> get(~p"/pricing")

      refute_receive {:mixpanel_track, [%{"event" => "page_viewed"} | _]}
    end

    test "the console (/app) is not pageview-tracked", %{conn: conn} do
      # Unauthenticated /app redirects (not a 200 html render), so no page_viewed.
      conn |> get(~p"/app")
      refute_receive {:mixpanel_track, [%{"event" => "page_viewed"} | _]}
    end
  end

  describe "MarketingAttribution.enforce_privacy_signal/1" do
    # A fetched session as a request arrives: seeding it marks a write, so the
    # marker is cleared to observe only what the plug itself does.
    defp gpc_conn(attribution) do
      build_conn()
      |> init_test_session(attribution_session(attribution))
      |> Map.update!(:private, &Map.delete(&1, :plug_session_info))
      |> put_req_header("sec-gpc", "1")
    end

    defp attribution_session(nil), do: %{}
    defp attribution_session(stored), do: %{analytics_campaign_attribution: stored}

    test "leaves the session unwritten when there is no click id to remove" do
      for stored <- [nil, %{"utm_source" => "partner"}] do
        conn = stored |> gpc_conn() |> EmisarWeb.MarketingAttribution.enforce_privacy_signal()

        refute conn.private[:plug_session_info]
        assert get_session(conn, :analytics_campaign_attribution) == stored
      end
    end

    test "removes a stored click id, and the whole entry when nothing else remains" do
      conn =
        %{"utm_source" => "partner", "twclid" => "private-click"}
        |> gpc_conn()
        |> EmisarWeb.MarketingAttribution.enforce_privacy_signal()

      assert get_session(conn, :analytics_campaign_attribution) == %{"utm_source" => "partner"}

      conn =
        %{"twclid" => "private-click"}
        |> gpc_conn()
        |> EmisarWeb.MarketingAttribution.enforce_privacy_signal()

      assert get_session(conn, :analytics_campaign_attribution) == nil
    end
  end

  test "footer subscribe carries the session's first-touch attribution", %{conn: conn} do
    conn =
      conn
      |> put_req_header("referer", "https://directory.example/listing?lead=private")
      |> get("/?utm_source=x&utm_medium=paid_social&utm_campaign=launch")

    assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

    email = "lead-#{System.unique_integer([:positive])}@example.com"
    conn |> recycle() |> post(~p"/subscribe", %{"email" => email, "source" => "footer"})

    assert_receive {:mixpanel_track, [%{"event" => "lead_captured", "properties" => props}]}
    assert props["source"] == "footer"
    assert props["utm_source"] == "x"
    assert props["utm_medium"] == "paid_social"
    assert props["utm_campaign"] == "launch"
    assert props["$initial_referrer"] == "https://directory.example/"
    assert props["$initial_referring_domain"] == "directory.example"
  end

  describe "identity" do
    setup do
      account = Fixtures.Accounts.create_account()

      member =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          email: "id-#{System.unique_integer([:positive])}@example.com",
          display_name: "Jane Op"
        )

      {:ok, member: member, account: account}
    end

    # The code's link from the mailbox, opened in the browser that asked for it.
    defp follow_code_link(conn) do
      assert_received {:email, sent}
      [_, token_id, secret] = Regex.run(~r"/sign_in/magic/([^/]+)/([0-9A-Z]{6})", sent.text_body)
      conn |> recycle() |> get(~p"/sign_in/magic/#{token_id}/#{secret}")
    end

    defp sign_up_params do
      %{
        "sign_up" => %{
          "email" => "founder-#{System.unique_integer([:positive])}@example.com",
          "full_name" => "Analytics Owner",
          "account_name" => "Analytics Co #{System.unique_integer([:positive])}"
        }
      }
    end

    test "a code sign-in sets the Member's profile and fires signed_in with the Member id", %{
      conn: conn,
      member: member,
      account: account
    } do
      enable_x_conversions()

      conn =
        get(
          conn,
          "/?utm_source=x&utm_medium=paid_social&utm_campaign=launch&twclid=existing-user-click"
        )

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      conn =
        conn
        |> recycle()
        |> post(~p"/app/#{account}/sign_in/email", %{"user" => %{"email" => member.email}})
        |> follow_code_link()

      refute get_session(conn, :analytics_campaign_attribution)

      assert_receive {:mixpanel_engage, [%{"$distinct_id" => id, "$set" => set} = update]}

      assert id == member.id
      assert set["$email"] == member.email
      assert set["$name"] == "Jane Op"
      refute Map.has_key?(update, "$set_once")

      assert_receive {:mixpanel_track, [%{"event" => "signed_in", "properties" => props}]}
      assert props["distinct_id"] == member.id
      assert props["$user_id"] == member.id
      assert props["auth_method"] == "magic_link"
      assert props["mfa"] == false
      assert props["utm_source"] == "x"
      assert props["utm_medium"] == "paid_social"
      assert props["utm_campaign"] == "launch"
      refute Map.has_key?(props, "$current_url")
      refute_receive {:x_ads_signup, _conversion}
    end

    test "the assigned experiment survives code request and verification", %{conn: conn} do
      landing =
        get(
          conn,
          "/?utm_source=x&utm_medium=paid_social&utm_campaign=test&utm_content=one&experiment=demo-first"
        )

      assert_receive {:mixpanel_track, [%{"properties" => %{"variant" => arm}}]}
      pending = landing |> recycle() |> post(~p"/sign_up", sign_up_params())

      assert_receive {:mixpanel_track,
                      [%{"event" => "sign_up_started", "properties" => %{"variant" => ^arm}}]}

      signed_in = follow_code_link(pending)

      assert_receive {:mixpanel_track,
                      [%{"event" => "sign_up_completed", "properties" => %{"variant" => ^arm}}]}

      assert_receive {:mixpanel_engage, [_, %{"$set_once" => first_touch}]}
      assert first_touch["initial_utm_source"] == "x"
      refute Map.has_key?(first_touch, "initial_variant")
      refute Map.has_key?(first_touch, "initial_has_x_click_id")
      refute get_session(signed_in, :marketing_entry)
    end

    test "a completed sign-up carries first-touch attribution", %{conn: conn} do
      enable_x_conversions()
      params = sign_up_params()

      conn =
        conn
        |> put_req_header("referer", "https://partner.example/guide?invite=private")
        |> get("/?utm_source=x&utm_medium=paid_social&utm_campaign=launch&twclid=x-click-123")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      pending = conn |> recycle() |> post(~p"/sign_up", params)
      assert_receive {:mixpanel_track, [%{"event" => "sign_up_started", "properties" => started}]}
      assert started["auth_method"] == "magic_link"
      assert started["utm_source"] == "x"
      assert started["utm_medium"] == "paid_social"
      assert started["utm_campaign"] == "launch"
      assert started["$initial_referrer"] == "https://partner.example/"
      assert started["$initial_referring_domain"] == "partner.example"
      assert "$device:" <> _ = started["distinct_id"]
      refute inspect(started) =~ params["sign_up"]["email"]
      refute inspect(started) =~ "x-click-123"
      assert_receive {:x_ads_signup, %{event_id: "lead", x_click_id: "x-click-123"}}
      refute_received {:mixpanel_track, [%{"event" => "sign_up_completed"}]}
      refute_received {:x_ads_signup, _conversion}

      follow_code_link(pending)

      assert_receive {:mixpanel_engage, [set_update, %{"$set_once" => set_once}]}
      assert set_update["$set"]["$email"] == params["sign_up"]["email"]
      assert set_once["initial_utm_source"] == "x"
      assert set_once["initial_utm_medium"] == "paid_social"
      assert set_once["initial_utm_campaign"] == "launch"
      assert set_once["$initial_referrer"] == "https://partner.example/"
      assert set_once["$initial_referring_domain"] == "partner.example"

      assert_receive {:mixpanel_track, [%{"event" => "sign_up_completed", "properties" => props}]}

      assert props["utm_source"] == "x"
      assert props["utm_medium"] == "paid_social"
      assert props["utm_campaign"] == "launch"
      assert props["$initial_referrer"] == "https://partner.example/"
      assert props["$initial_referring_domain"] == "partner.example"
      refute_received {:mixpanel_track, [%{"event" => "sign_up_started"}]}

      assert_receive {:x_ads_signup, %{event_id: "signup"} = conversion}
      assert conversion.x_click_id == "x-click-123"
      refute inspect(conversion) =~ params["sign_up"]["email"]
    end

    test "GPC on sign-up completion prevents an attributed X conversion", %{conn: conn} do
      enable_x_conversions()

      conn = get(conn, "/?utm_source=x&utm_campaign=launch&twclid=gpc-before-complete")
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed"}]}

      started = conn |> recycle() |> post(~p"/sign_up", sign_up_params())
      assert_receive {:mixpanel_track, [%{"event" => "sign_up_started"}]}
      assert_receive {:x_ads_signup, %{event_id: "lead", x_click_id: "gpc-before-complete"}}

      follow_code_link_with_gpc(started)

      assert_receive {:mixpanel_engage, _updates}
      assert_receive {:mixpanel_track, [%{"event" => "sign_up_completed"}]}
      refute_receive {:x_ads_signup, _conversion}
    end

    test "repeated submissions and resends count once until the signup is verified", %{conn: conn} do
      params = sign_up_params()

      started =
        conn
        |> get("/?utm_source=x&utm_campaign=launch")
        |> recycle()
        |> post(~p"/sign_up", params)

      assert_receive {:mixpanel_track, [%{"event" => "sign_up_started"}]}
      assert_received {:email, _first_sent}

      repeated = started |> recycle() |> post(~p"/sign_up", params)
      assert_received {:email, _replacement}
      resent = repeated |> recycle() |> post(~p"/sign_in/magic/resend")

      follow_code_link(resent)

      assert_receive {:mixpanel_track, [%{"event" => "sign_up_completed"}]}
      refute_receive {:mixpanel_track, [%{"event" => "sign_up_started"}]}
    end

    test "an expired attempt allows another start for the same address", %{conn: conn} do
      params = sign_up_params()
      pending = post(conn, ~p"/sign_up", params)
      assert_receive {:mixpanel_track, [%{"event" => "sign_up_started"}]}
      expired_at = DateTime.add(DateTime.utc_now(), -16, :minute)

      Fixtures.Auth.backdate_token_inserted_at!(
        get_session(pending, :magic_link_token_id),
        expired_at
      )

      pending |> recycle() |> post(~p"/sign_up", params)
      assert_receive {:mixpanel_track, [%{"event" => "sign_up_started"}]}
      refute_received {:mixpanel_track, [%{"event" => "sign_up_completed"}]}
    end

    test "a refused signup does not count as a start", %{conn: conn} do
      enable_x_conversions()
      invalid = put_in(sign_up_params(), ["sign_up", "email"], "")
      response = conn |> get("/?twclid=rejected") |> recycle() |> post(~p"/sign_up", invalid)
      assert redirected_to(response) == ~p"/sign_up"
      refute_receive {:x_ads_signup, _}
      refute_receive {:mixpanel_track, [%{"event" => "sign_up_started"}]}
    end

    test "sign-out fires signed_out once per Member that ended", %{conn: conn, member: member} do
      other = Fixtures.Memberships.create_membership(email: member.email)
      conn |> log_in_member(member) |> log_in_member(other) |> delete(~p"/sign_out")

      for _member <- 1..2 do
        assert_receive {:mixpanel_track, [%{"event" => "signed_out", "properties" => props}]}
        assert props["distinct_id"] in [member.id, other.id]
      end

      refute_receive {:mixpanel_track, [%{"event" => "signed_out"}]}
    end
  end

  describe "console (LiveView) pageviews" do
    test "a console mount fires page_viewed — authenticated, with the path", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)
      assert is_nil(owner.last_active_at)

      {:ok, _lv, _html} = live(conn, ~p"/app/#{account.slug}")

      assert %DateTime{} = Emisar.Repo.reload!(owner).last_active_at
      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["authenticated"] == true
      assert props["distinct_id"] == owner.id
      assert props["$user_id"] == owner.id
      # Path is normalized — the account slug collapses to :account so console
      # pages aggregate (UUID detail segments collapse to :id the same way).
      assert props["path"] == "/app/:account"
      # The client IP is forwarded (test peer, since no x-forwarded-for header).
      assert props["ip"]
      # account_id rides every console event so Group Analytics can roll usage
      # up by account (the group key).
      assert props["account_id"] == account.id
    end

    test "a console pageview's $current_url drops the query and the slug", %{conn: conn} do
      {conn, _owner, account} = register_and_log_in(conn)

      {:ok, _lv, _html} = live(conn, ~p"/app/#{account.slug}?code=WXYZ-1234")

      assert_receive {:mixpanel_track, [%{"event" => "page_viewed", "properties" => props}]}
      assert props["$current_url"] == "http://www.example.com/app/:account"
      assert props["path"] == "/app/:account"
    end

    test "the disconnected render does not touch membership activity", %{conn: conn} do
      {conn, owner, account} = register_and_log_in(conn)

      conn = get(conn, ~p"/app/#{account.slug}")

      assert html_response(conn, 200)
      assert is_nil(Emisar.Repo.reload!(owner).last_active_at)
    end
  end

  defp follow_code_link_with_gpc(started) do
    assert_received {:email, sent}
    [_, token_id, secret] = Regex.run(~r"/sign_in/magic/([^/]+)/([0-9A-Z]{6})", sent.text_body)

    started
    |> recycle()
    |> put_req_header("sec-gpc", "1")
    |> get(~p"/sign_in/magic/#{token_id}/#{secret}")
  end

  defp enable_x_conversions do
    parent = self()

    ids = %{
      home: "home",
      engaged: "engaged",
      registration: "registration",
      lead: "lead",
      signup: "signup"
    }

    Emisar.Config.put_override(:emisar, :x_ads_conversions, %{event_ids: ids})

    Emisar.Config.put_override(:emisar, :x_ads_conversion_sender, fn _config, event ->
      send(parent, {:x_ads_signup, event})
      :ok
    end)
  end
end
