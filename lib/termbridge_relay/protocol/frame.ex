defmodule TermbridgeRelay.Protocol.Frame do
  @moduledoc """
  Binary wire framing and relay envelope codec matching `packages/protocol/src/frame.ts`.

  Wire frame:
      <<type::8, payload::binary>>
      0 = Control (msgpack-encoded map)
      1 = PtyOut  (<<sid::16, raw::binary>>)
      2 = PtyIn   (<<sid::16, raw::binary>>)
      3 = PtyResize (<<sid::16, cols::16, rows::16>>)

  Relay <-> Host envelope:
      <<client_id::unsigned-big-32, frame::binary>>
  """

  @type_control 0
  @type_pty_out 1
  @type_pty_in 2
  @type_pty_resize 3
  # Raw bidirectional byte-stream tunnel frames (transparent to Relay).
  @type_stream_open 16
  @type_stream_data 17
  @type_stream_close 18
  @type_stream_error 19
  @type_stream_half_close 20
  @type_stream_open_ok 21

  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @type frame ::
          {:control, map()}
          | {:pty_out, non_neg_integer(), binary()}
          | {:pty_in, non_neg_integer(), binary()}
          | {:pty_resize, non_neg_integer(), non_neg_integer(), non_neg_integer()}
          | {:stream_open, non_neg_integer(), binary()}
          | {:stream_data, non_neg_integer(), binary()}
          | {:stream_close, non_neg_integer()}
          | {:stream_error, non_neg_integer(), binary()}
          | {:stream_half_close, non_neg_integer()}
          | {:stream_open_ok, non_neg_integer()}

  @spec encode_control(map()) :: binary()
  def encode_control(msg) when is_map(msg) do
    packed = Msgpax.pack!(msg, iodata: false)
    <<@type_control, packed::binary>>
  end

  @spec encode_pty_out(non_neg_integer(), binary()) :: binary()
  def encode_pty_out(sid, data) when is_integer(sid) and is_binary(data) do
    <<@type_pty_out, sid::unsigned-big-16, data::binary>>
  end

  @spec encode_pty_in(non_neg_integer(), binary()) :: binary()
  def encode_pty_in(sid, data) when is_integer(sid) and is_binary(data) do
    <<@type_pty_in, sid::unsigned-big-16, data::binary>>
  end

  @spec encode_pty_resize(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: binary()
  def encode_pty_resize(sid, cols, rows) do
    <<@type_pty_resize, sid::unsigned-big-16, cols::unsigned-big-16, rows::unsigned-big-16>>
  end

  @spec encode_stream_open(non_neg_integer(), binary()) :: binary()
  def encode_stream_open(stream_id, target)
      when is_integer(stream_id) and stream_id >= 0 and is_binary(target) do
    <<@type_stream_open, stream_id::unsigned-big-32, target::binary>>
  end

  @spec encode_stream_data(non_neg_integer(), binary()) :: binary()
  def encode_stream_data(stream_id, data)
      when is_integer(stream_id) and stream_id >= 0 and is_binary(data) do
    <<@type_stream_data, stream_id::unsigned-big-32, data::binary>>
  end

  @spec encode_stream_close(non_neg_integer()) :: binary()
  def encode_stream_close(stream_id) when is_integer(stream_id) and stream_id >= 0 do
    <<@type_stream_close, stream_id::unsigned-big-32>>
  end

  @spec encode_stream_error(non_neg_integer(), binary()) :: binary()
  def encode_stream_error(stream_id, reason)
      when is_integer(stream_id) and stream_id >= 0 and is_binary(reason) do
    <<@type_stream_error, stream_id::unsigned-big-32, reason::binary>>
  end

  @spec encode_stream_half_close(non_neg_integer()) :: binary()
  def encode_stream_half_close(stream_id) when is_integer(stream_id) and stream_id >= 0 do
    <<@type_stream_half_close, stream_id::unsigned-big-32>>
  end

  @spec encode_stream_open_ok(non_neg_integer()) :: binary()
  def encode_stream_open_ok(stream_id) when is_integer(stream_id) and stream_id >= 0 do
    <<@type_stream_open_ok, stream_id::unsigned-big-32>>
  end

  @spec decode_frame(binary()) :: {:ok, frame()} | {:error, String.t()}
  def decode_frame(<<@type_control, body::binary>>) do
    case Msgpax.unpack(body) do
      {:ok, msg} when is_map(msg) -> {:ok, {:control, msg}}
      {:ok, _other} -> {:error, "control payload must be a map"}
      {:error, reason} -> {:error, "invalid msgpack control payload: #{inspect(reason)}"}
    end
  end

  def decode_frame(<<@type_pty_out, sid::unsigned-big-16, data::binary>>) do
    {:ok, {:pty_out, sid, data}}
  end

  def decode_frame(<<@type_pty_in, sid::unsigned-big-16, data::binary>>) do
    {:ok, {:pty_in, sid, data}}
  end

  def decode_frame(
        <<@type_pty_resize, sid::unsigned-big-16, cols::unsigned-big-16, rows::unsigned-big-16>>
      ) do
    {:ok, {:pty_resize, sid, cols, rows}}
  end

  def decode_frame(<<@type_stream_open, stream_id::unsigned-big-32, target::binary>>) do
    {:ok, {:stream_open, stream_id, target}}
  end

  def decode_frame(<<@type_stream_data, stream_id::unsigned-big-32, data::binary>>) do
    {:ok, {:stream_data, stream_id, data}}
  end

  def decode_frame(<<@type_stream_close, stream_id::unsigned-big-32>>) do
    {:ok, {:stream_close, stream_id}}
  end

  def decode_frame(<<@type_stream_error, stream_id::unsigned-big-32, reason::binary>>) do
    {:ok, {:stream_error, stream_id, reason}}
  end

  def decode_frame(<<@type_stream_half_close, stream_id::unsigned-big-32>>) do
    {:ok, {:stream_half_close, stream_id}}
  end

  def decode_frame(<<@type_stream_open_ok, stream_id::unsigned-big-32>>) do
    {:ok, {:stream_open_ok, stream_id}}
  end

  def decode_frame(<<type::8, _::binary>>) do
    {:error, "unknown frame type #{type}"}
  end

  def decode_frame(_), do: {:error, "empty or malformed binary frame"}

  @spec encode_envelope(non_neg_integer(), binary()) :: binary()
  def encode_envelope(client_id, frame)
      when is_integer(client_id) and client_id >= 0 and is_binary(frame) do
    <<client_id::unsigned-big-32, frame::binary>>
  end

  @spec decode_envelope(binary()) :: {:ok, non_neg_integer(), binary()} | {:error, String.t()}
  def decode_envelope(<<client_id::unsigned-big-32, frame::binary>>) when byte_size(frame) > 0 do
    {:ok, client_id, frame}
  end

  def decode_envelope(_), do: {:error, "malformed relay envelope"}

  @doc """
  Validates a `hello` control message against the schema in `packages/protocol/src/messages.ts`.
  """
  @spec validate_hello(map()) :: {:ok, map()} | {:error, String.t()}
  def validate_hello(%{"t" => "hello"} = msg) do
    with {:ok, role} <- validate_role(msg["role"]),
         {:ok, host_id} <- validate_host_id(msg["hostId"]),
         {:ok, name} <- validate_optional_string(msg["name"], "name"),
         {:ok, wants_hosts} <- validate_optional_bool(msg["wantsHosts"], "wantsHosts"),
         {:ok, wants_topology} <- validate_optional_bool(msg["wantsTopology"], "wantsTopology"),
         {:ok, replace_existing} <-
           validate_optional_bool(msg["replaceExisting"], "replaceExisting"),
         {:ok, host_instance_id} <-
           validate_optional_uuid(msg["hostInstanceId"], "hostInstanceId"),
         {:ok, client_instance_id} <-
           validate_optional_uuid(msg["clientInstanceId"], "clientInstanceId") do
      {:ok,
       %{
         role: role,
         host_id: host_id,
         name: name,
         wants_hosts: wants_hosts == true,
         wants_topology: wants_topology == true,
         replace_existing: replace_existing != false,
         host_instance_id: host_instance_id,
         client_instance_id: client_instance_id
       }}
    end
  end

  def validate_hello(_), do: {:error, "first frame must be hello"}

  defp validate_role("host"), do: {:ok, :host}
  defp validate_role("client"), do: {:ok, :client}
  defp validate_role(_), do: {:error, "invalid role"}

  defp validate_host_id(id) when is_binary(id) and byte_size(id) <= 128, do: {:ok, id}
  defp validate_host_id(_), do: {:error, "invalid hostId"}

  defp validate_optional_string(nil, _field), do: {:ok, nil}
  defp validate_optional_string(%Msgpax.Ext{type: 0}, _field), do: {:ok, nil}
  defp validate_optional_string(val, _field) when is_binary(val), do: {:ok, val}
  defp validate_optional_string(_, field), do: {:error, "invalid #{field}"}

  defp validate_optional_bool(nil, _field), do: {:ok, nil}
  defp validate_optional_bool(%Msgpax.Ext{type: 0}, _field), do: {:ok, nil}
  defp validate_optional_bool(val, _field) when is_boolean(val), do: {:ok, val}
  defp validate_optional_bool(_, field), do: {:error, "invalid #{field}"}

  defp validate_optional_uuid(nil, _field), do: {:ok, nil}
  defp validate_optional_uuid(%Msgpax.Ext{type: 0}, _field), do: {:ok, nil}

  defp validate_optional_uuid(val, field) when is_binary(val) do
    if Regex.match?(@uuid_regex, val), do: {:ok, val}, else: {:error, "invalid #{field}"}
  end

  defp validate_optional_uuid(_, field), do: {:error, "invalid #{field}"}
end
