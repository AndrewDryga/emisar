defmodule EmisarWeb.CachedBodyReader do
  @moduledoc """
  Custom body reader for `Plug.Parsers`. Security boundaries that verify
  request bytes or exact JSON value slices must retain the body before the
  ordinary parser consumes it.

  For all other routes this is a no-op pass-through. Cached bodies double the
  request's transient memory, so the allow-list stays deliberately small and
  every listed route enforces its own request-size limit.
  """

  @cached_body_limits %{
    "/api/mcp/rpc" => 128 * 1024,
    "/webhooks/paddle" => 1024 * 1024
  }

  # Bodies we bound WITHOUT caching — the route verifies no bytes, so retaining
  # a copy would double the request's memory for nothing.
  #
  # Postmark authenticates with Basic Auth, not a body signature, and its
  # bounce/complaint events are a few hundred bytes; 64 KiB is generous headroom
  # for an unsigned endpoint anyone on the internet can POST to.
  #
  # The device-grant pair is unauthenticated by design (acquiring a credential
  # is the point) and carries the largest anonymous per-IP allowance in the app
  # (600/min on the poll). Both bodies are a short client-id list or one device
  # code, so 8 KiB is already orders of magnitude of headroom.
  @bounded_body_limits %{
    "/engagement" => 8 * 1024,
    "/webhooks/postmark" => 64 * 1024,
    "/api/mcp/device_authorization" => 8 * 1024,
    "/api/mcp/device_token" => 8 * 1024
  }

  # SCIM is unauthenticated until the controller pipeline runs, so Plug's ~8 MB
  # default was parsed before the bearer was even looked at — the rate limiter's
  # per-request allowance multiplied by that is a lot of bytes an anonymous
  # caller can make us hold. The largest legitimate SCIM body is a group
  # replace, which the domain already caps at 5,000 member ids; 2 MB clears that
  # with room to spare.
  #
  # `/oauth/` and `/runner/` are the same shape: parsed before any credential is
  # looked at, behind 60/min and 120/min anonymous IP allowances. An OAuth
  # registration or token request is a handful of short strings; a runner
  # enrollment is bounded by the domain's own 64 KiB `labels` cap, so 128 KiB
  # clears the largest legitimate one.
  @bounded_body_prefixes %{
    "/scim/v2/" => 2 * 1024 * 1024,
    "/oauth/" => 64 * 1024,
    "/runner/" => 128 * 1024
  }

  def read_body(conn, opts) do
    opts = bound_length(opts, body_limit(canonical_path(conn), conn))

    case Plug.Conn.read_body(conn, opts) do
      {:ok, body, conn} ->
        maybe_cache_body(conn, body)

      {:more, body, conn} ->
        # Preserve Plug.Parsers' size limit behavior. The JSON parser converts
        # this to a controlled :too_large response; caching a partial signed
        # payload would be both useless and misleading.
        {:more, body, conn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_cache_body(conn, body) do
    if Map.has_key?(@cached_body_limits, canonical_path(conn)) do
      {:ok, body, Plug.Conn.assign(conn, :raw_body, body)}
    else
      {:ok, body, conn}
    end
  end

  @doc """
  The path the router will match, spelled the way these tables spell it.

  `conn.request_path` is the raw request target; the router matches
  `conn.path_info`, which drops empty segments and decodes each one. Keyed on
  the raw string, `/webhooks/postmark/` and `//scim/v2/Users` reached the same
  controllers with `Plug.Parsers`' ~8 MB default instead of these caps, and
  `/api/mcp/rpc/` skipped the raw-body cache the signature check needs.
  """
  @spec canonical_path(Plug.Conn.t()) :: String.t()
  def canonical_path(%Plug.Conn{path_info: segments}), do: "/" <> Enum.join(segments, "/")

  defp body_limit("/api/mcp/rpc", conn) do
    EmisarWeb.MCP.AttestationTransport.body_limit(
      Plug.Conn.get_req_header(conn, "emisar-attestation")
    )
  end

  defp body_limit(path, _conn) do
    case Map.get(@cached_body_limits, path) do
      nil -> bounded_limit(path)
      limit -> limit
    end
  end

  defp bounded_limit(path) do
    case Map.get(@bounded_body_limits, path) do
      nil -> prefix_limit(path)
      limit -> limit
    end
  end

  defp prefix_limit(path) do
    Enum.find_value(@bounded_body_prefixes, fn {prefix, limit} ->
      if String.starts_with?(path, prefix), do: limit
    end)
  end

  defp bound_length(opts, nil), do: opts

  defp bound_length(opts, limit) do
    Keyword.update(opts, :length, limit, &min(&1, limit))
  end
end
