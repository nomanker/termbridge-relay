defmodule TermbridgeRelay.Redaction do
  @moduledoc """
  Sanitizes sensitive credentials (`secret`, `discovery_token`, query parameters,
  and room IDs) from GenServer `format_status/1` crash dumps and log messages.
  """

  @sensitive_keys MapSet.new([
                    :secret,
                    :discovery_token,
                    :password,
                    :token,
                    "secret",
                    "discovery_token",
                    "discoveryToken",
                    "password",
                    "token"
                  ])

  @url_keys MapSet.new([
              :relay_url,
              :resolved_url,
              :discovery_url,
              "relay_url",
              "relayUrl",
              "resolved_url",
              "discovery_url",
              "discoveryUrl"
            ])

  @room_path_regex ~r/\A(\/r\/)([a-f0-9]{8})[a-f0-9]{56}\z/i

  @spec redact_state(term()) :: term()
  def redact_state(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, v} ->
      cond do
        MapSet.member?(@sensitive_keys, k) ->
          {k, redact_secret(v)}

        MapSet.member?(@url_keys, k) and is_binary(v) ->
          {k, redact_url(v)}

        true ->
          {k, redact_state(v)}
      end
    end)
  end

  def redact_state(list) when is_list(list), do: Enum.map(list, &redact_state/1)

  def redact_state(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&redact_state/1) |> List.to_tuple()
  end

  def redact_state(other), do: other

  @spec redact_url(term()) :: term()
  def redact_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    if trimmed == "" do
      ""
    else
      uri = URI.parse(trimmed)

      redacted_path =
        case uri.path do
          path when is_binary(path) ->
            Regex.replace(@room_path_regex, path, "\\1\\2...")

          other ->
            other
        end

      redacted_query =
        if is_binary(uri.query) and uri.query != "" do
          "[REDACTED]"
        else
          nil
        end

      redacted_userinfo =
        if is_binary(uri.userinfo) and uri.userinfo != "" do
          "[REDACTED]"
        else
          nil
        end

      URI.to_string(%{
        uri
        | path: redacted_path,
          query: redacted_query,
          userinfo: redacted_userinfo
      })
    end
  end

  def redact_url(other), do: other

  defp redact_secret(nil), do: nil
  defp redact_secret(""), do: ""
  defp redact_secret(_), do: "[REDACTED]"
end
