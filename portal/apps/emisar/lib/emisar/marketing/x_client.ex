defmodule Emisar.Marketing.XClient do
  @moduledoc false

  @api_version 12

  def send_conversion(config, event) do
    with {:ok, request} <- build_request(config, event) do
      post(request)
    end
  end

  # Finch can raise or exit on pool checkout. Keep the signed request and
  # exception out of task crash reports and handle this like a timeout.
  defp post(request) do
    request
    |> Finch.request(Emisar.Finch, receive_timeout: 5_000)
    |> result()
  rescue
    RuntimeError -> {:error, {:transport, :pool}}
  catch
    :exit, _reason -> {:error, {:transport, :pool}}
  end

  @doc false
  def result({:ok, %Finch.Response{status: 200, body: body}}) do
    case Jason.decode(body) do
      {:ok, %{"data" => %{"conversions_processed" => 1}}} -> :ok
      _ -> {:error, :unprocessed}
    end
  end

  def result({:ok, %Finch.Response{status: status}}), do: {:error, {:http, status}}
  def result({:error, reason}), do: {:error, {:transport, reason}}

  @doc false
  def build_request(config, event) do
    url = "https://ads-api.x.com/#{@api_version}/measurement/conversions/#{config.pixel_id}"

    payload = %{
      "conversions" => [
        %{
          "conversion_id" => event.conversion_id,
          "conversion_time" => event.conversion_time,
          "event_id" => event.event_id,
          "identifiers" => [%{"twclid" => event.x_click_id}]
        }
      ]
    }

    with {:ok, body} <- Jason.encode(payload),
         {:ok, authorization} <- authorization_header(url, config) do
      headers = [
        {"authorization", authorization},
        {"content-type", "application/json"},
        {"accept", "application/json"}
      ]

      {:ok, Finch.build(:post, url, headers, body)}
    end
  end

  defp authorization_header(url, config) do
    credentials =
      OAuther.credentials(
        consumer_key: config.consumer_key,
        consumer_secret: config.consumer_secret,
        token: config.access_token,
        token_secret: config.access_token_secret
      )

    try do
      signed_params = OAuther.sign("post", url, [], credentials)
      {{"Authorization", value}, _request_params} = OAuther.header(signed_params)
      {:ok, value}
    rescue
      _exception -> {:error, :authorization}
    end
  end
end
