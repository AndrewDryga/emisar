defmodule EmisarWeb.Analytics do
  @moduledoc """
  Web boundary for product analytics — the conn-aware layer over
  `Emisar.Analytics`. emisar tracks without an analytics identifier cookie: an
  anonymous visitor is a weekly-rotating salted hash of IP + User-Agent
  (`Emisar.Crypto.anonymous_visitor_id/1` — the Plausible/Fathom model: no
  client storage, unlinkable across weeks), and an authenticated person is the
  Member id of the workspace session the request resolved (one person in several
  workspaces is several profiles). The only cookie the site sets is
  the functional CSRF/session cookie — never an analytics identifier. That
  encrypted session carries bounded first-touch attribution until sign-in so
  pageviews and conversions in the same browser session keep their traffic
  source.

  This Mixpanel path is first-party product analytics, not advertising
  conversion measurement, so it has no DNT/GPC opt-out gate. Provider click
  attribution is privacy-filtered by `EmisarWeb.MarketingAttribution` before
  `Emisar.Marketing` reports it. This module owns the
  request-derived bits Mixpanel can't see for a server-to-server call: the
  `$device:` identity + anon→user merge, the client IP (→ geo), the UA-parsed
  browser/OS/device, and the URL/referrer. Domain value-moment events live in
  `Emisar.Analytics.Events`.
  """

  import Plug.Conn
  alias Emisar.{Accounts, Analytics, Crypto}
  alias EmisarWeb.MarketingAttribution, as: WebAttribution

  # Console detail-page id segments to collapse so `path` doesn't explode.
  @uuid_re ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

  # -- Funnel events ---------------------------------------------------

  @doc "Fire a `page_viewed` for the current (marketing/auth) request."
  def track_pageview(conn) do
    {distinct_id, opts} = identity(conn)

    props =
      Map.merge(
        %{"path" => analytics_path(conn.request_path), "authenticated" => authenticated?(conn)},
        WebAttribution.campaign(conn)
      )

    props = Map.merge(props, conn.assigns[:engagement_page] || %{})
    emit(conn, "page_viewed", distinct_id, props, opts)
    :ok
  end

  @doc "Send one batch through the existing anonymous identity and server analytics client."
  def track_engagement(conn, page, events) do
    {id, opts} = identity(conn)

    properties =
      conn
      |> request_props()
      |> Map.drop(["$referrer", "$referring_domain"])
      |> Map.put("$current_url", "#{conn.scheme}://#{conn.host}#{page["path"]}")
      |> Map.merge(WebAttribution.stored_campaign(conn))
      |> Map.merge(page)

    batch = Enum.map(events, fn {event, fields} -> {event, Map.merge(properties, fields)} end)
    Analytics.track_many(batch, id, Keyword.put(opts, :ip, client_ip(conn)))
  end

  @doc "Fire a marketing `lead_captured` (footer subscribe)."
  def track_lead_captured(conn, source) do
    {distinct_id, opts} = identity(conn)
    props = Map.merge(%{"source" => source}, WebAttribution.campaign(conn))
    emit(conn, "lead_captured", distinct_id, props, opts)
    :ok
  end

  @doc """
  Fire a `page_viewed` for a console (LiveView) navigation. The console is a
  LiveView app, so its in-app navigation never hits a controller — this is
  driven by the `:track_pageviews` `on_mount` hook (`handle_params`), with the
  `uri` + the mount-captured `%RequestContext{}`. Always authenticated
  (distinct_id = the Member id). The path is normalized (account slug + detail
  UUIDs collapsed to `/app/:account/…/:id`) so console pages aggregate.
  `$current_url` carries the same normalized path and drops userinfo, query and
  fragment: console queries hold device codes and filter values.
  """
  def track_console_pageview(%Accounts.Membership{} = member, account, uri, context) do
    %URI{scheme: scheme, host: host, port: port, path: path} = URI.parse(uri)
    path = normalize_console_path(path)
    current_url = URI.to_string(%URI{scheme: scheme, host: host, port: port, path: path})
    ua = EmisarWeb.UserAgent.parse(context.user_agent)

    props =
      %{
        "path" => path,
        "authenticated" => true,
        "$current_url" => current_url,
        "$browser" => ua.browser,
        "$browser_version" => ua.browser_version,
        "$os" => ua.os,
        "$device" => ua.device
      }
      |> put_account(account)

    Analytics.track("page_viewed", member.id, props, user_id: member.id, ip: context.ip_address)
    set_account_group(account)
  end

  # -- Identity transitions (called from UserAuth) ---------------------

  @doc """
  On a completed sign-in: refresh the Member's people profile, then track
  `sign_up_completed` (a brand-new workspace) or `signed_in`, sending the
  same-week anonymous `device_id` + the Member id so Mixpanel merges the
  pre-signup journey to the Member. Returns `conn` (pipeline-friendly).
  """
  def track_authentication(
        conn,
        %Accounts.Membership{} = member,
        auth_method,
        mfa,
        registered?,
        attribution
      ) do
    method = to_string(auth_method)
    %{campaign: campaign} = attribution
    # Page diagnostics and experiment assignment belong to events only.
    people_opts =
      campaign
      |> Map.drop(~w(landing_page has_x_click_id experiment variant))
      |> people_attribution_opts(registered?)

    Analytics.set_people(
      member.id,
      %{
        "$name" => Accounts.member_display_name(member),
        "$email" => member.email,
        "auth_method" => method
      },
      people_opts
    )

    event = if registered?, do: "sign_up_completed", else: "signed_in"

    # Magic-link request paths contain one-time credentials. Override the
    # request enrichment so they are compacted out before leaving the app.
    props =
      Map.merge(%{"auth_method" => method, "mfa" => mfa, "$current_url" => nil}, campaign)

    emit(conn, event, member.id, props, device_id: device_id(conn), user_id: member.id)
    conn
  end

  @doc "Track the initial accepted code request for a signup attempt."
  def track_sign_up_started(conn, true) do
    {distinct_id, opts} = identity(conn)
    props = Map.merge(%{"auth_method" => "magic_link"}, WebAttribution.campaign(conn))
    emit(conn, "sign_up_started", distinct_id, props, opts)
    conn
  end

  def track_sign_up_started(conn, false), do: conn

  @doc "On sign-out: track `signed_out` once per Member whose session ended. Returns `conn`."
  def track_sign_out(conn, members) when is_list(members) do
    Enum.each(members, fn member ->
      emit(conn, "signed_out", member.id, %{}, user_id: member.id)
    end)

    conn
  end

  # -- internals -------------------------------------------------------

  # distinct_id + merge opts. Anonymous = the cookieless weekly device hash,
  # `$device:`-prefixed so Mixpanel treats it as a mergeable device (not a
  # separate identified user). Identified = the Member id of the workspace
  # session this request resolved (+ the device hash, so the first post-login
  # event merges the same-week anonymous journey). Marketing pages resolve no
  # workspace, so they stay anonymous even for a signed-in browser.
  defp identity(conn) do
    case conn.assigns[:current_membership] do
      nil ->
        id = device_id(conn)
        {"$device:" <> id, [device_id: id]}

      %Accounts.Membership{id: member_id} ->
        {member_id, [user_id: member_id, device_id: device_id(conn)]}
    end
  end

  # The cookieless, weekly-rotating anonymous id for this request.
  defp device_id(conn), do: Crypto.anonymous_visitor_id(fingerprint(conn))

  defp fingerprint(conn), do: "#{client_ip(conn)}|#{user_agent(conn)}"

  # Every web event carries the enrichment Mixpanel can't derive from a
  # server-to-server call: the client IP (→ $city/$region/country geo), the
  # UA-parsed browser/OS/device, and the URL/referrer. Nils are dropped by track.
  defp emit(conn, event, distinct_id, props, opts) do
    props = Map.merge(request_props(conn), props)
    opts = Keyword.put_new(opts, :ip, client_ip(conn))
    Analytics.track(event, distinct_id, props, opts)
  end

  defp request_props(conn) do
    ua = EmisarWeb.UserAgent.parse(user_agent(conn))
    referrer = List.first(get_req_header(conn, "referer"))

    %{
      "$browser" => ua.browser,
      "$browser_version" => ua.browser_version,
      "$os" => ua.os,
      "$device" => ua.device,
      "$current_url" => current_url(conn),
      "$referrer" => sanitize_referrer(referrer),
      "$referring_domain" => referring_domain(referrer)
    }
  end

  defp people_attribution_opts(_attribution, false), do: []
  defp people_attribution_opts(attribution, true) when map_size(attribution) == 0, do: []

  defp people_attribution_opts(attribution, true) do
    initial =
      Map.new(attribution, fn
        {"$initial_referrer" = key, value} -> {key, value}
        {"$initial_referring_domain" = key, value} -> {key, value}
        {key, value} -> {"initial_#{key}", value}
      end)

    [set_once: initial]
  end

  # The real client IP (x-forwarded-for-aware), reusing the canonical extractor —
  # Mixpanel resolves geo from it and does not store the raw IP as a property.
  defp client_ip(conn), do: EmisarWeb.RequestContext.from_conn(conn).ip_address

  defp user_agent(conn), do: List.first(get_req_header(conn, "user-agent"))

  defp current_url(conn), do: "#{conn.scheme}://#{conn.host}#{analytics_path(conn.request_path)}"

  defp authenticated?(conn), do: conn.assigns[:current_membership] != nil

  defp sanitize_referrer(nil), do: nil

  defp sanitize_referrer(referrer) do
    uri = URI.parse(referrer)
    path = analytics_path(uri.path || "")
    URI.to_string(%{uri | path: path, query: nil, fragment: nil})
  end

  defp referring_domain(nil), do: nil
  defp referring_domain(referrer), do: URI.parse(referrer).host

  defp analytics_path(path) do
    case String.split(path, "/", trim: true) do
      ["accept_invitation", _token] -> "/accept_invitation/:token"
      ["sign_in", "magic", _token_id, _secret] -> "/sign_in/magic/:token_id/:secret"
      _other -> path
    end
  end

  # Console detail pages embed the account slug + run/runner UUIDs, which would
  # explode `path` cardinality (every run id = a unique page). Normalize to
  # templates so they aggregate: /app/acme/runs/<uuid> → /app/:account/runs/:id.
  defp normalize_console_path(path) do
    case String.split(path, "/") do
      ["", "app", _account | rest] ->
        Enum.join(["", "app", ":account" | Enum.map(rest, &mask_id/1)], "/")

      _ ->
        path
    end
  end

  defp mask_id(segment) do
    if Regex.match?(@uuid_re, segment), do: ":id", else: segment
  end

  # `account_id` rides every console event so Mixpanel Group Analytics can roll
  # usage up by account (the group key); the group PROFILE (name) is set
  # alongside. Both no-op without the paid add-on (`set_group` is gated).
  defp put_account(props, %{id: id}), do: Map.put(props, "account_id", id)
  defp put_account(props, _), do: props

  defp set_account_group(%{id: id, name: name}),
    do: Analytics.set_group("account_id", id, %{"$name" => name})

  defp set_account_group(_), do: :ok
end
