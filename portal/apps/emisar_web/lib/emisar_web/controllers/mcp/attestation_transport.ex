defmodule EmisarWeb.MCP.AttestationTransport do
  @moduledoc """
  The v5 proof travels in a header. The larger v6 proof travels in request
  metadata, with a required header marker that older portals reject.
  """
  alias Emisar.RawJSON
  alias Emisar.Runs

  @marker "emisar-attestation-v6"
  @meta_key "dev.emisar/attestation"
  @frame_bytes 128 * 1024
  # Covers the metadata member, delimiters and optional _meta object.
  @metadata_overhead 64

  def body_limit([@marker]),
    do: @frame_bytes + Runs.max_pq_attestation_bytes() + @metadata_overhead

  def body_limit(_headers), do: @frame_bytes

  def read(tree, headers, size) do
    proof = RawJSON.fetch(tree, ["params", "_meta", @meta_key])
    carrier(proof, headers, tree, size)
  end

  defp carrier(:error, [@marker], _tree, _size), do: :error
  defp carrier(:error, headers, _tree, size) when size <= @frame_bytes, do: {:ok, headers}

  defp carrier({:ok, %RawJSON.Node{type: :string, value: proof}}, [@marker], tree, size) do
    with true <- byte_size(proof) in 1..Runs.max_pq_attestation_bytes(),
         true <- size - byte_size(proof) <= @frame_bytes + @metadata_overhead,
         {:ok, %{value: "tools/call"}} <- RawJSON.fetch(tree, ["method"]),
         {:ok, %{value: "run_action"}} <- RawJSON.fetch(tree, ["params", "name"]) do
      {:ok, {:v6, proof}}
    else
      _ -> :error
    end
  end

  defp carrier(_proof, _headers, _tree, _size), do: :error
end
