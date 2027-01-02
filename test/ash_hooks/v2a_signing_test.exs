# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.V2aSigningTest do
  use ExUnit.Case, async: true

  alias AshHooks.Signing

  @endpoint "ep_2fVZdC8Kx9TR4ZoCqHWt3NnLgRb"
  @id "msg_2KWPBgLlAfxdpx2AI54pPJ85f4W"
  @ts 1_674_087_231
  @payload ~s({"type":"contact.created","timestamp":"2022-11-03T20:26:10.344522Z","data":{"id":"1f81eb52-5198-4599-803e-771906343485"}})
  @signature "v2a,kG9XaxZjAEpKB8KeQQb5G1Xp73YH5Rf5gxoWe7cg1kYMiyspdtZXe9w+dAwKeOurAwxfqmlOG/QR4m9s37DzAg=="

  test "the published Standard Webhooks v2a example verifies with its pinned endpoint ID" do
    public = "whpk_" <> "uWKK13PfwqyOgrqT0OrWKcS2uVD7e89+oUKnkoPjx7w="
    headers = headers(@signature)

    assert {:ok, %{id: @id, timestamp: @ts}} =
             Signing.verify(@payload, headers, public, now: @ts, endpoint_id: @endpoint)

    assert {:error, :invalid_signature} =
             Signing.verify(@payload, headers, public, now: @ts, endpoint_id: "second-endpoint")

    assert {:error, :invalid_signature} = Signing.verify(@payload, headers, public, now: @ts)
  end

  defp headers(signature) do
    %{
      "webhook-id" => @id,
      "webhook-timestamp" => Integer.to_string(@ts),
      "webhook-signature" => signature
    }
  end
end
