defmodule Emisar.Marketing.XClientTest do
  use ExUnit.Case, async: true
  alias Emisar.Marketing.XClient

  test "builds the OAuth-signed X conversion request" do
    config = %{
      consumer_key: "consumer-key",
      consumer_secret: "consumer-secret",
      access_token: "access-token",
      access_token_secret: "access-secret",
      pixel_id: "re0km"
    }

    event = %{
      event_id: "tw-re0km-re0v9",
      conversion_id: String.duplicate("a", 64),
      conversion_time: "2026-07-21T08:36:02.206Z",
      x_click_id: "x-click-123"
    }

    assert {:ok, request} = XClient.build_request(config, event)
    assert request.method == "POST"
    assert request.host == "ads-api.x.com"
    assert request.path == "/12/measurement/conversions/re0km"

    assert {"authorization", "OAuth " <> authorization} =
             List.keyfind(request.headers, "authorization", 0)

    assert authorization =~ ~s(oauth_consumer_key="consumer-key")
    refute authorization =~ "consumer-secret"
    refute authorization =~ "access-secret"

    assert Jason.decode!(request.body) == %{
             "conversions" => [
               %{
                 "event_id" => event.event_id,
                 "conversion_id" => event.conversion_id,
                 "conversion_time" => event.conversion_time,
                 "identifiers" => [%{"twclid" => event.x_click_id}]
               }
             ]
           }
  end

  test "only accepts an acknowledgement for the one conversion submitted" do
    ok = ~s({"data":{"conversions_processed":1,"debug_id":"opaque"}})
    assert XClient.result({:ok, %Finch.Response{status: 200, body: ok}}) == :ok

    for body <- [
          "",
          "{}",
          "not json",
          ~s({"data":{"conversions_processed":0}}),
          ~s({"data":{"conversions_processed":2}})
        ] do
      assert XClient.result({:ok, %Finch.Response{status: 200, body: body}}) ==
               {:error, :unprocessed}
    end

    for status <- [202, 204, 401, 429, 503] do
      assert XClient.result({:ok, %Finch.Response{status: status, body: ok}}) ==
               {:error, {:http, status}}
    end

    assert XClient.result({:error, :timeout}) == {:error, {:transport, :timeout}}
  end
end
