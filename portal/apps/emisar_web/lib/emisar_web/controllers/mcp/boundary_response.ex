defmodule EmisarWeb.MCP.BoundaryResponse do
  @moduledoc """
  Shapes JSON-RPC errors raised before MCP method dispatch.

  A parsed request's string or integer id is safe to echo. A valid notification
  has no id and must receive no response body, even when the HTTP status is an
  error. Callers handling malformed or oversized input opt out of inspecting the
  body because no request id can be trusted at that point.
  """

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]
  alias EmisarWeb.MCP.{ResponseBudget, ValidationError}

  @type option :: {:inspect_body, boolean()} | {:data, map()}

  @spec send_error(Plug.Conn.t(), Plug.Conn.status(), integer(), String.t(), [option()]) ::
          Plug.Conn.t()
  def send_error(conn, status, code, message, opts \\ []) do
    inspect_body? = Keyword.get(opts, :inspect_body, true)

    conn = put_status(conn, status)

    if inspect_body? and notification?(conn.body_params) do
      conn
      |> send_resp(status, "")
      |> halt()
    else
      conn
      |> json(%{
        jsonrpc: "2.0",
        id: request_id(conn.body_params, inspect_body?),
        error: error_object(code, message, Keyword.get(opts, :data))
      })
      |> halt()
    end
  end

  @doc false
  def rate_limited(conn, retry_after) do
    # Fires before authentication, so client metadata beyond the tool
    # placeholder is absent by construction — the event is a volume signal.
    :ok = ValidationError.log_dispatch_rejected(conn, nil, "rate_limited")

    send_error(
      conn,
      :too_many_requests,
      -32_000,
      "Too many requests. Retry in #{retry_after}s."
    )
  end

  @doc false
  def workspace_rate_limited(conn, retry_after) do
    :ok = ValidationError.log_dispatch_rejected(conn, nil, "rate_limited")

    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> send_error(
      :too_many_requests,
      -32_000,
      "This workspace has used its MCP request allowance for this minute. Retry in #{retry_after}s."
    )
  end

  defp error_object(code, message, nil), do: %{code: code, message: message}
  defp error_object(code, message, data), do: %{code: code, message: message, data: data}

  defp notification?(%{"jsonrpc" => "2.0", "method" => method} = request)
       when is_binary(method),
       do: not Map.has_key?(request, "id")

  defp notification?(_request), do: false

  defp request_id(%{"jsonrpc" => "2.0", "method" => method, "id" => id}, true)
       when is_binary(method) and (is_binary(id) or is_integer(id)) do
    # A pre-dispatch error echoes this id; drop one past the envelope bound
    # rather than reflecting a 128 KiB body-sized string back into the frame.
    if ResponseBudget.valid_request_id?(id), do: id
  end

  defp request_id(_request, _inspect_body?), do: nil
end
