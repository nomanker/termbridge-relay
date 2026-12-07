defmodule TermbridgeRelay.Protocol.CloseCode do
  @moduledoc """
  Application-level WebSocket close codes matching `packages/relay/src/index.ts`.
  """

  @auth_failed 4001
  @bad_handshake 4002
  @no_host_online 4003
  @ambiguous_host 4004
  @host_not_found 4005
  @host_gone 4006
  @replaced 4007
  @quota_exceeded 4008
  @tenant_revoked 4009

  def auth_failed, do: @auth_failed
  def bad_handshake, do: @bad_handshake
  def no_host_online, do: @no_host_online
  def ambiguous_host, do: @ambiguous_host
  def host_not_found, do: @host_not_found
  def host_gone, do: @host_gone
  def replaced, do: @replaced
  def quota_exceeded, do: @quota_exceeded
  def tenant_revoked, do: @tenant_revoked

  @doc """
  RFC 6455 caps close reasons at 123 UTF-8 bytes.
  Truncates on valid UTF-8 codepoint boundaries and appends `…` (3 bytes).
  """
  @spec truncate_reason(String.t()) :: String.t()
  def truncate_reason(message) when is_binary(message) do
    if byte_size(message) <= 123 do
      message
    else
      take_utf8_bytes(message, 120, "") <> "…"
    end
  end

  defp take_utf8_bytes(<<>>, _remaining, acc), do: acc

  defp take_utf8_bytes(<<char::utf8, rest::binary>>, remaining, acc) do
    encoded = <<char::utf8>>
    size = byte_size(encoded)

    if size <= remaining do
      take_utf8_bytes(rest, remaining - size, acc <> encoded)
    else
      acc
    end
  end

  defp take_utf8_bytes(<<_invalid, rest::binary>>, remaining, acc) do
    take_utf8_bytes(rest, remaining, acc)
  end
end
