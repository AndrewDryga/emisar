defmodule EmisarWeb.MCP.AttestationTransportTest do
  use ExUnit.Case, async: true
  alias Emisar.RawJSON
  alias EmisarWeb.MCP.AttestationTransport

  @marker "emisar-attestation-v6"

  test "the v6 marker and a single proof must arrive together on run_action" do
    proof = String.duplicate("x", 24_000)

    for {name, meta, headers, expected} <- [
          {"run_action", %{}, [@marker], :error},
          {"run_action", %{"dev.emisar/attestation" => proof}, [], :error},
          {"run_action", %{"dev.emisar/attestation" => proof}, [@marker, "other"], :error},
          {"run_action", %{"dev.emisar/attestation" => nil}, [@marker], :error},
          {"get_action", %{"dev.emisar/attestation" => proof}, [@marker], :error},
          {"run_action", %{"dev.emisar/attestation" => proof}, [@marker], {:ok, {:v6, proof}}}
        ] do
      body = Jason.encode!(%{method: "tools/call", params: %{name: name, _meta: meta}})
      {:ok, tree} = RawJSON.parse(body)
      assert AttestationTransport.read(tree, headers, byte_size(body)) == expected
      assert AttestationTransport.read(tree, headers, byte_size(body) + 131_072) == :error
    end
  end
end
