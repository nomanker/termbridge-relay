defmodule TermbridgeRelay.Settings do
  @moduledoc """
  Resolves local machine client/host settings from explicit options,
  environment variables, and `~/.termbridge/settings.json` (matching
  `packages/settings/src/index.ts`).
  """

  @middle_port 8001

  @spec settings_path() :: String.t()
  def settings_path do
    System.get_env("TB_SETTINGS") || Path.join([System.user_home!(), ".termbridge", "settings.json"])
  end

  @spec load_file() :: map()
  def load_file do
    path = settings_path()

    with {:ok, raw} <- File.read(path),
         {:ok, map} when is_map(map) <- Jason.decode(raw) do
      map
    else
      _ -> %{}
    end
  end

  @spec resolve_relay_url(keyword()) :: String.t()
  def resolve_relay_url(opts \\ []) do
    cond do
      is_binary(opts[:relay_url]) and opts[:relay_url] != "" ->
        middle_to_url(opts[:relay_url])

      is_binary(System.get_env("RELAY_URL")) and System.get_env("RELAY_URL") != "" ->
        middle_to_url(System.get_env("RELAY_URL"))

      true ->
        case Map.get(load_file(), "middle") do
          m when is_binary(m) and m != "" -> middle_to_url(m)
          _ -> "ws://127.0.0.1:7400"
        end
    end
  end

  @spec resolve_secret(keyword()) :: String.t() | nil
  def resolve_secret(opts \\ []) do
    cond do
      Keyword.has_key?(opts, :secret) ->
        nonempty(opts[:secret])

      is_binary(System.get_env("TB_SECRET")) and System.get_env("TB_SECRET") != "" ->
        System.get_env("TB_SECRET")

      true ->
        nonempty(Map.get(load_file(), "secret"))
    end
  end

  @spec resolve_tls_pin(keyword()) :: String.t() | nil
  def resolve_tls_pin(opts \\ []) do
    raw =
      cond do
        Keyword.has_key?(opts, :tls_pin) ->
          opts[:tls_pin]

        is_binary(System.get_env("TB_TLS_PIN")) and System.get_env("TB_TLS_PIN") != "" ->
          System.get_env("TB_TLS_PIN")

        true ->
          Map.get(load_file(), "tlsPin")
      end

    normalize_pin(raw)
  end

  @spec resolve_discovery_url(keyword()) :: String.t() | nil
  def resolve_discovery_url(opts \\ []) do
    cond do
      Keyword.has_key?(opts, :discovery_url) ->
        nonempty(opts[:discovery_url])

      is_binary(System.get_env("TB_DISCOVERY_URL")) and System.get_env("TB_DISCOVERY_URL") != "" ->
        nonempty(System.get_env("TB_DISCOVERY_URL"))

      true ->
        nonempty(Map.get(load_file(), "discoveryUrl"))
    end
  end

  @spec resolve_discovery_token(keyword()) :: String.t() | nil
  def resolve_discovery_token(opts \\ []) do
    cond do
      Keyword.has_key?(opts, :discovery_token) ->
        nonempty(opts[:discovery_token])

      is_binary(System.get_env("TB_DISCOVERY_TOKEN")) and
          System.get_env("TB_DISCOVERY_TOKEN") != "" ->
        nonempty(System.get_env("TB_DISCOVERY_TOKEN"))

      true ->
        nonempty(Map.get(load_file(), "discoveryToken"))
    end
  end

  @spec resolve_herdr_socket(keyword()) :: String.t()
  def resolve_herdr_socket(opts \\ []) do
    cond do
      is_binary(opts[:herdr_socket]) and opts[:herdr_socket] != "" ->
        opts[:herdr_socket]

      is_binary(System.get_env("TB_HERDR_SOCKET")) and System.get_env("TB_HERDR_SOCKET") != "" ->
        System.get_env("TB_HERDR_SOCKET")

      is_binary(System.get_env("HERDR_SOCKET_PATH")) and
          System.get_env("HERDR_SOCKET_PATH") != "" ->
        System.get_env("HERDR_SOCKET_PATH")

      true ->
        config_path =
          System.get_env("HERDR_CONFIG_PATH") ||
            Path.join([System.user_home!(), ".config", "herdr", "config.toml"])

        Path.join(Path.dirname(config_path), "herdr.sock")
    end
  end

  @spec resolve_host_id(keyword()) :: String.t()
  def resolve_host_id(opts \\ []) do
    nonempty(opts[:host_id]) ||
      nonempty(System.get_env("TB_HOST_ID")) ||
      nonempty(System.get_env("HOST_ID")) ||
      default_host_id()
  end

  @spec resolve_host_name(keyword()) :: String.t()
  def resolve_host_name(opts \\ []) do
    nonempty(opts[:host_name]) ||
      nonempty(System.get_env("TB_HOST_NAME")) ||
      nonempty(System.get_env("HOST_NAME")) ||
      hostname()
  end

  @spec middle_to_url(String.t()) :: String.t()
  def middle_to_url(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      Regex.match?(~r/\Awss?:\/\//i, trimmed) -> trimmed
      Regex.match?(~r/:\d+\z/, trimmed) -> "ws://" <> trimmed
      true -> "ws://#{trimmed}:#{@middle_port}"
    end
  end

  @spec normalize_pin(term()) :: String.t() | nil
  def normalize_pin(pin) when is_binary(pin) do
    cleaned = pin |> String.replace(~r/[^a-fA-F0-9]/, "") |> String.downcase()
    if cleaned != "", do: cleaned, else: nil
  end

  def normalize_pin(_), do: nil

  defp nonempty(s) when is_binary(s) do
    t = String.trim(s)
    if t != "", do: t, else: nil
  end

  defp nonempty(_), do: nil

  defp default_host_id do
    clean =
      hostname()
      |> String.downcase()
      |> String.replace(~r/\.local\z/i, "")
      |> String.replace(~r/[^a-z0-9._-]+/, "-")
      |> String.trim("-")

    "herdr-" <> if(clean != "", do: clean, else: "host")
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, charlist} -> List.to_string(charlist)
      _ -> "localhost"
    end
  end
end
