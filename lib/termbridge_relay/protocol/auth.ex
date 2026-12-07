defmodule TermbridgeRelay.Protocol.Auth do
  @moduledoc """
  Cryptographic helpers for Termbridge relay authentication and room routing.

  Matches:
    * `packages/settings/src/index.ts` (`makeNonce`, `hmacHex`, `verifyMac`)
    * `packages/cloudflare-relay/src/index.ts` (`roomMatchesSecret`, `validMac`)
    * `packages/cli/src/pairing.ts` (`roomIdForSecret`, `pairingCode`)
  """

  @room_id_regex ~r/\A[a-f0-9]{64}\z/i
  @hex_64_regex ~r/\A[a-f0-9]{64}\z/i
  @pairing_code_prefix "tb1_"

  @spec generate_nonce() :: String.t()
  def generate_nonce do
    :crypto.strong_rand_bytes(32)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Generates a 32-byte URL-safe base64 secret (43 chars, no padding),
  identical to `officialPairing` in `packages/cli/src/pairing.ts`.
  """
  @spec generate_secret() :: String.t()
  def generate_secret do
    :crypto.strong_rand_bytes(32)
    |> Base.url_encode64(padding: false)
  end

  @spec pairing_code(String.t()) :: String.t()
  def pairing_code(secret) when is_binary(secret) do
    @pairing_code_prefix <> secret
  end

  @spec room_id_for_secret(String.t()) :: String.t()
  def room_id_for_secret(secret) when is_binary(secret) do
    :crypto.hash(:sha256, secret)
    |> Base.encode16(case: :lower)
  end

  @spec valid_room_id?(term()) :: boolean()
  def valid_room_id?(room_id) when is_binary(room_id) do
    Regex.match?(@room_id_regex, room_id)
  end

  def valid_room_id?(_), do: false

  @spec normalize_room_id(String.t()) :: String.t()
  def normalize_room_id(room_id) when is_binary(room_id) do
    String.downcase(room_id)
  end

  @doc """
  Verifies that `secret` (32..256 bytes) hashes via SHA-256 to `room_id`.
  Uses constant-time comparison.
  """
  @spec room_matches_secret?(String.t(), String.t()) :: boolean()
  def room_matches_secret?(room_id, secret)
      when is_binary(room_id) and is_binary(secret) do
    len = byte_size(secret)

    if len >= 32 and len <= 256 and valid_room_id?(room_id) do
      expected = :crypto.hash(:sha256, secret)

      case Base.decode16(room_id, case: :mixed) do
        {:ok, supplied} when byte_size(supplied) == 32 ->
          Plug.Crypto.secure_compare(expected, supplied)

        _ ->
          false
      end
    else
      false
    end
  end

  def room_matches_secret?(_, _), do: false

  @spec hmac_hex(String.t() | nil, String.t()) :: String.t()
  def hmac_hex(nil, _nonce), do: ""
  def hmac_hex("", _nonce), do: ""

  def hmac_hex(secret, nonce) when is_binary(secret) and is_binary(nonce) do
    :crypto.mac(:hmac, :sha256, secret, nonce)
    |> Base.encode16(case: :lower)
  end

  @spec verify_mac?(String.t(), String.t(), term()) :: boolean()
  def verify_mac?(secret, nonce, mac)
      when is_binary(secret) and byte_size(secret) > 0 and is_binary(nonce) and is_binary(mac) do
    if Regex.match?(@hex_64_regex, mac) do
      expected = :crypto.mac(:hmac, :sha256, secret, nonce)

      case Base.decode16(mac, case: :mixed) do
        {:ok, supplied} when byte_size(supplied) == 32 ->
          Plug.Crypto.secure_compare(expected, supplied)

        _ ->
          false
      end
    else
      false
    end
  end

  def verify_mac?(_, _, _), do: false

  @spec random_uuid() :: String.t()
  def random_uuid do
    <<a::32, b::16, c::12, d::14, e::48, _::6>> = :crypto.strong_rand_bytes(16)
    <<u0::32, u1::16, u2::16, u3::16, u4::48>> = <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>

    :io_lib.format(
      "~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b",
      [u0, u1, u2, u3, u4]
    )
    |> IO.iodata_to_binary()
  end
end
