defmodule EmisarWeb.MarketingAttribution do
  @moduledoc """
  Browser-session boundary for first-touch traffic attribution.

  Only allowlisted, byte-bounded values enter the encrypted session. Mixpanel
  consumes the UTM campaign and external-referrer properties; X conversion
  delivery may consume `twclid` unless the browser sends Global Privacy Control.
  """

  import Plug.Conn
  @session_key :analytics_campaign_attribution
  @campaign_params ~w(utm_source utm_medium utm_campaign utm_term utm_content)
  @campaign_touch_params @campaign_params ++ ["twclid"]
  @referrer_params ["$initial_referrer", "$initial_referring_domain"]
  @analytics_params @campaign_params ++ @referrer_params
  @stored_params @campaign_touch_params ++ @referrer_params
  @value_max_bytes 255
  # The session cookie also carries up to six workspace sessions, a return path
  # and a sign-in ceremony within its 4 KB, so the whole map is bounded too.
  # What is already stored keeps its place (first touch); newly seen values take
  # only the room left, in the order `@stored_params` lists.
  @total_max_bytes 512

  @doc "Persist bounded first-touch campaign and external-referrer attribution."
  def capture(conn) do
    stored = session_params(conn)
    current = current_params(conn)
    attribution = stored |> merge_first_touch(current) |> bound_total(stored)

    if attribution != stored do
      put_session(conn, @session_key, attribution)
    else
      conn
    end
  end

  @doc """
  Drop the first-touch attribution. An invitee finishing through the
  workspace's identity provider is signing in, not signing up, and its SSO
  step needs the session cookie's room; sign-in clears the attribution anyway.
  """
  def drop(conn), do: conn |> delete_session(@session_key) |> delete_session(:marketing_entry)

  @doc "Remove advertising attribution immediately when the browser sends GPC."
  def enforce_privacy_signal(conn) do
    if global_privacy_control?(conn) do
      delete_x_click_id(conn)
    else
      conn
    end
  end

  @doc "Return the first-touch analytics attribution and eligible X click identifier."
  def current(conn) do
    attribution(conn, first_touch_params(conn))
  end

  @doc "Read advertising eligibility only from the encrypted first-touch session."
  def stored(conn), do: attribution(conn, session_params(conn))

  defp attribution(conn, params) do
    %{
      campaign: analytics_properties(conn, params),
      x_click_id: eligible_x_click_id(conn, params)
    }
  end

  @doc "Return the first-touch properties suitable for product analytics."
  def campaign(conn), do: current(conn).campaign

  @doc "Read only session attribution for browser signals. POST fields cannot set campaign data."
  def stored_campaign(conn), do: analytics_properties(conn, session_params(conn))

  @doc "Keep the public landing page and optional demo placement in the existing session."
  def capture_entry(conn, path) do
    if get_session(conn, :marketing_entry) do
      conn
    else
      put_session(conn, :marketing_entry, {path, placement(conn, path)})
    end
  end

  # A tagged ad can opt into one placement test. The URL never selects the arm.
  defp placement(
         %{
           query_params: %{
             "experiment" => "demo-first",
             "utm_campaign" => campaign,
             "utm_content" => creative
           }
         } = conn,
         "/"
       ) do
    case session_params(conn) do
      %{
        "utm_source" => "x",
        "utm_medium" => "paid_social",
        "utm_campaign" => ^campaign,
        "utm_content" => ^creative
      } ->
        Enum.random(["control", "demo_first"])

      _ ->
        nil
    end
  end

  defp placement(_conn, _path), do: nil

  defp analytics_properties(conn, params) do
    props = Map.take(params, @analytics_params)

    case get_session(conn, :marketing_entry) do
      {landing, variant} ->
        props =
          Map.merge(props, %{
            "landing_page" => landing,
            "has_x_click_id" => is_binary(eligible_x_click_id(conn, params))
          })

        if variant,
          do: Map.merge(props, %{"experiment" => "demo-first", "variant" => variant}),
          else: props

      nil ->
        props
    end
  end

  defp global_privacy_control?(conn) do
    conn
    |> get_req_header("sec-gpc")
    |> Enum.any?(&(&1 == "1"))
  end

  defp first_touch_params(conn) do
    merge_first_touch(session_params(conn), current_params(conn))
  end

  defp current_params(conn) do
    query_params =
      conn
      |> fetch_query_params()
      |> Map.fetch!(:query_params)
      # Only campaign keys come from the URL; the referrer pair is derived from
      # a real external Referer below, never typed into a query string.
      |> Map.take(@campaign_touch_params)
      |> normalize()

    referrer_params = conn |> external_referrer_params() |> normalize()
    params = Map.merge(query_params, referrer_params)

    if global_privacy_control?(conn), do: Map.delete(params, "twclid"), else: params
  end

  defp merge_first_touch(stored, current) do
    stored
    |> put_first_group(current, @campaign_touch_params)
    |> put_first_group(current, @referrer_params)
  end

  defp put_first_group(stored, current, keys) do
    if Enum.any?(keys, &Map.has_key?(stored, &1)) do
      stored
    else
      Map.merge(stored, Map.take(current, keys))
    end
  end

  defp external_referrer_params(conn) do
    referrer = conn |> get_req_header("referer") |> List.first() |> parse_http_referrer()

    case referrer do
      %URI{} = uri ->
        host = normalize_host(uri.host)

        if same_site?(normalize_host(conn.host), host) do
          %{}
        else
          %{
            "$initial_referrer" => referrer_origin(uri, host),
            "$initial_referring_domain" => host
          }
        end

      nil ->
        %{}
    end
  end

  defp parse_http_referrer(referrer) when is_binary(referrer) do
    case URI.parse(referrer) do
      %URI{scheme: scheme, host: host} = uri
      when is_binary(scheme) and is_binary(host) and host != "" ->
        if String.downcase(scheme) in ["http", "https"], do: uri

      _ ->
        nil
    end
  end

  defp parse_http_referrer(_referrer), do: nil

  defp referrer_origin(uri, host) do
    URI.to_string(%URI{
      scheme: String.downcase(uri.scheme),
      host: host,
      port: uri.port,
      path: "/"
    })
  end

  defp normalize_host(host), do: host |> String.downcase() |> String.trim_trailing(".")

  defp same_site?(request_host, referrer_host) do
    request_host == referrer_host or
      String.ends_with?(request_host, "." <> referrer_host) or
      String.ends_with?(referrer_host, "." <> request_host)
  end

  defp session_params(conn) do
    conn
    |> get_session(@session_key)
    |> normalize()
  end

  defp eligible_x_click_id(conn, params) do
    if params["utm_source"] in [nil, "x", "twitter"] and not global_privacy_control?(conn),
      do: params["twclid"]
  end

  # Only an actual removal writes the session: Plug marks even an unchanged
  # put_session or an absent-key delete_session for rewriting the cookie.
  defp delete_x_click_id(conn) do
    params = session_params(conn)

    cond do
      not Map.has_key?(params, "twclid") -> conn
      map_size(params) == 1 -> delete_session(conn, @session_key)
      true -> put_session(conn, @session_key, Map.delete(params, "twclid"))
    end
  end

  defp normalize(params) when is_map(params) do
    Enum.reduce(@stored_params, %{}, fn key, attribution ->
      case Map.get(params, key) do
        value when is_binary(value) -> put_value(attribution, key, value)
        _ -> attribution
      end
    end)
  end

  defp normalize(_params), do: %{}

  defp bound_total(attribution, stored) do
    {kept, left} = admit(stored, %{}, @total_max_bytes)
    {bounded, _left} = admit(Map.drop(attribution, Map.keys(kept)), kept, left)
    bounded
  end

  defp admit(values, bounded, left) do
    Enum.reduce(@stored_params, {bounded, left}, fn key, {bounded, left} ->
      with {:ok, value} <- Map.fetch(values, key),
           size = byte_size(key) + byte_size(value),
           true <- size <= left do
        {Map.put(bounded, key, value), left - size}
      else
        _absent_or_too_big -> {bounded, left}
      end
    end)
  end

  # A click ID is an opaque token. Never truncate it or pass free-form query
  # values such as email addresses or URLs through to the ad provider.
  defp put_value(attribution, "twclid", value) do
    if byte_size(value) in 1..@value_max_bytes and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, value),
      do: Map.put(attribution, "twclid", value),
      else: attribution
  end

  defp put_value(attribution, key, value) do
    value =
      value |> String.trim() |> normalize_case(key) |> String.byte_slice(0, @value_max_bytes)

    if value == "", do: attribution, else: Map.put(attribution, key, value)
  end

  defp normalize_case(value, key) when key in ["utm_source", "utm_medium"],
    do: String.downcase(value)

  defp normalize_case(value, _key), do: value
end
