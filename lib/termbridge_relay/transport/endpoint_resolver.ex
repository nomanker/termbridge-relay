defmodule TermbridgeRelay.Transport.EndpointResolver do
  @moduledoc """
  Generic HTTP(S) dynamic Relay endpoint resolver.

  When `discovery_url` is configured (with an optional Bearer token), performs an
  HTTP GET request to resolve the current Relay IP/host/URL and applies it to
  the profile's `relay_url` template (e.g. `wss://{ip}:8001` or
  `wss://{ip}:8001/r/<roomId>`).

  Design guarantees:
    * Accepts any valid routable IPv4, IPv6, hostname, or `ws(s)://` URL
      (not limited to RFC1918 LAN ranges).
    * Never logs or leaks `discovery_token` in errors.
    * Strict isolation: returns an explicit error on failure and never falls
      back to any other relay or profile.
  """

  @default_timeout_ms 6_000
  @default_port 8001
  @room_path_regex ~r/\A\/r\/[a-f0-9]{64}\z/i
  @ws_url_keys ~w(relay_url relayUrl relay ws_url wsUrl url)
  @host_keys ~w(ip host address ipv4 public_ip private_ip lan_ip endpoint value)
  @nested_keys ~w(data result device)

  @spec resolve(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve(relay_template, opts \\ []) when is_binary(relay_template) do
    discovery_url = normalize_str(Keyword.get(opts, :discovery_url))
    discovery_token = normalize_str(Keyword.get(opts, :discovery_token))
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    if is_nil(discovery_url) do
      trimmed = String.trim(relay_template)

      if trimmed == "" do
        {:error, :missing_relay_url}
      else
        {:ok, trimmed}
      end
    else
      with :ok <- validate_discovery_url(discovery_url),
           {:ok, body} <- http_get(discovery_url, discovery_token, timeout_ms),
           {:ok, extracted, port_hint} <- parse_response_body(body) do
        apply_template(extracted, port_hint, String.trim(relay_template))
      end
    end
  end

  @doc false
  @spec parse_response_body(binary()) :: {:ok, String.t(), pos_integer() | nil} | {:error, term()}
  def parse_response_body(body) when is_binary(body) do
    trimmed = String.trim(body)

    if trimmed == "" do
      {:error, :empty_discovery_response}
    else
      case Jason.decode(trimmed) do
        {:ok, map} when is_map(map) ->
          extract_from_map(map)

        {:ok, str} when is_binary(str) ->
          validate_extracted(String.trim(str), nil)

        _ ->
          extract_from_plain_text(trimmed)
      end
    end
  end

  @doc false
  @spec apply_template(String.t(), pos_integer() | nil, String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def apply_template(extracted, port_hint, template) do
    cond do
      Regex.match?(~r/\Awss?:\/\//i, extracted) ->
        {:ok, preserve_room_path(extracted, template)}

      true ->
        formatted_host = format_host_for_uri(extracted)

        url =
          cond do
            template == "" ->
              "wss://#{formatted_host}:#{port_hint || @default_port}"

            Regex.match?(~r/\{(ip|host)\}/i, template) ->
              replaced = Regex.replace(~r/\{(ip|host)\}/i, template, formatted_host)

              if is_integer(port_hint) and Regex.match?(~r/\{port\}/i, replaced) do
                Regex.replace(~r/\{port\}/i, replaced, Integer.to_string(port_hint))
              else
                replaced
              end

            Regex.match?(~r/\Awss?:\/\//i, template) ->
              replace_uri_host(template, extracted, port_hint)

            true ->
              "wss://#{formatted_host}:#{port_hint || @default_port}"
          end

        case URI.parse(url) do
          %URI{scheme: s, host: h} when s in ["ws", "wss"] and is_binary(h) and h != "" ->
            {:ok, url}

          _ ->
            {:error, {:invalid_resolved_url, url}}
        end
    end
  end

  # --- HTTP Client ---

  defp validate_discovery_url(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" ->
        :ok

      _ ->
        {:error, :invalid_discovery_url}
    end
  end

  defp http_get(url, token, timeout_ms) do
    _ = Application.ensure_all_started(:inets)
    _ = Application.ensure_all_started(:ssl)

    headers =
      [
        {~c"accept", ~c"application/json, text/plain"},
        {~c"user-agent", ~c"TermBridge-Herdr/0.10"}
      ] ++
        if is_binary(token) and token != "" do
          [{~c"authorization", String.to_charlist("Bearer " <> token)}]
        else
          []
        end

    uri = URI.parse(url)
    connect_timeout = min(timeout_ms, 5_000)

    http_opts =
      [
        timeout: timeout_ms,
        connect_timeout: connect_timeout,
        autoredirect: true
      ] ++
        if String.downcase(uri.scheme || "") == "https" do
          host_charlist = String.to_charlist(uri.host || "")

          [
            ssl: [
              verify: :verify_peer,
              cacerts: :public_key.cacerts_get(),
              depth: 3,
              server_name_indication: host_charlist,
              customize_hostname_check: [
                match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
              ]
            ]
          ]
        else
          []
        end

    case :httpc.request(:get, {String.to_charlist(url), headers}, http_opts, body_format: :binary) do
      {:ok, {{_http_ver, status, _reason}, _resp_headers, body}} when status in 200..299 ->
        {:ok, body}

      {:ok, {{_http_ver, status, _reason}, _resp_headers, _body}} ->
        {:error, {:discovery_http_error, status}}

      {:error, reason} ->
        {:error, {:discovery_request_failed, format_httpc_reason(reason)}}
    end
  end

  defp format_httpc_reason({:failed_connect, details}) when is_list(details) do
    case Enum.find_value(details, fn
           {:inet, _addr, reason} -> reason
           _ -> nil
         end) do
      nil -> :connect_failed
      reason -> reason
    end
  end

  defp format_httpc_reason(reason), do: reason

  # --- Response Extraction ---

  defp extract_from_map(map) do
    candidates =
      [map] ++
        Enum.flat_map(@nested_keys, fn k ->
          case Map.get(map, k) do
            nested when is_map(nested) -> [nested]
            _ -> []
          end
        end)

    port_hint = Enum.find_value(candidates, &extract_port/1)

    ws_url =
      Enum.find_value(candidates, fn m ->
        Enum.find_value(@ws_url_keys, fn k ->
          case Map.get(m, k) do
            v when is_binary(v) ->
              t = String.trim(v)
              if Regex.match?(~r/\Awss?:\/\//i, t), do: t, else: nil

            _ ->
              nil
          end
        end)
      end)

    if ws_url do
      {:ok, ws_url, port_hint}
    else
      host =
        Enum.find_value(candidates, fn m ->
          Enum.find_value(@host_keys, fn k ->
            case Map.get(m, k) do
              v when is_binary(v) ->
                t = String.trim(v)
                if t != "", do: t, else: nil

              _ ->
                nil
            end
          end)
        end)

      case host do
        nil -> {:error, :discovery_missing_ip}
        value -> validate_extracted(value, port_hint)
      end
    end
  end

  defp extract_from_plain_text(text) do
    token =
      text
      |> String.split(~r/[\s,;]+/, trim: true)
      |> Enum.find(fn tok ->
        Regex.match?(~r/\Awss?:\/\//i, tok) or valid_host_token?(tok)
      end)

    case token do
      nil -> {:error, :discovery_unparseable_response}
      tok -> validate_extracted(tok, nil)
    end
  end

  defp validate_extracted(value, port_hint) do
    cond do
      Regex.match?(~r/\Awss?:\/\//i, value) ->
        {:ok, value, port_hint}

      valid_host_token?(value) ->
        {:ok, value, port_hint}

      true ->
        {:error, {:discovery_invalid_host, value}}
    end
  end

  defp valid_host_token?(token) when is_binary(token) do
    trimmed = token |> String.trim() |> String.trim_leading("[") |> String.trim_trailing("]")

    cond do
      trimmed == "" or String.length(trimmed) > 253 ->
        false

      String.contains?(trimmed, ["/", "?", "#", "@", " ", "\t", "\n"]) ->
        false

      match?({:ok, _}, :inet.parse_address(String.to_charlist(trimmed))) ->
        true

      Regex.match?(~r/\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*\z/, trimmed) ->
        true

      true ->
        false
    end
  end

  defp extract_port(map) when is_map(map) do
    case Map.get(map, "port") do
      p when is_integer(p) and p in 1..65_535 ->
        p

      p when is_binary(p) ->
        case Integer.parse(String.trim(p)) do
          {n, ""} when n in 1..65_535 -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp preserve_room_path(ws_url, template) do
    t_uri = URI.parse(template)
    u_uri = URI.parse(ws_url)

    if is_binary(t_uri.path) and Regex.match?(@room_path_regex, t_uri.path) and
         (is_nil(u_uri.path) or u_uri.path in ["", "/"]) do
      URI.to_string(%{u_uri | path: t_uri.path})
    else
      ws_url
    end
  end

  defp replace_uri_host(template, host, port_hint) do
    uri = URI.parse(template)
    explicit_port? = Regex.match?(~r/\Awss?:\/\/(\[[^\]]+\]|[^\/:]+):\d+/i, template)
    clean_host = host |> String.trim_leading("[") |> String.trim_trailing("]")

    port =
      cond do
        explicit_port? -> uri.port
        is_integer(port_hint) -> port_hint
        true -> uri.port
      end

    URI.to_string(%{uri | host: clean_host, port: port})
  end

  defp format_host_for_uri(host) do
    clean = String.trim(host)

    cond do
      String.starts_with?(clean, "[") and String.ends_with?(clean, "]") -> clean
      String.contains?(clean, ":") -> "[#{clean}]"
      true -> clean
    end
  end

  defp normalize_str(s) when is_binary(s) do
    t = String.trim(s)
    if t != "", do: t, else: nil
  end

  defp normalize_str(_), do: nil
end
