defmodule TermbridgeRelay.Herdr.PhoneUseClientTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Herdr.{CliDaemon, PhoneUseClient}
  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Transport.RelayClient

  defp start_relay_and_mock_phone(opts \\ []) do
    allow_phone_use = Keyword.get(opts, :allow_phone_use, true)
    Application.put_env(:termbridge_relay, :tenant_mode, :open)
    secret = Auth.generate_secret()

    {:ok, server_pid} =
      Bandit.start_link(
        plug: TermbridgeRelay.Web.Router,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    Process.unlink(server_pid)

    on_exit(fn ->
      try do
        ThousandIsland.stop(server_pid)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)
    room_id = Auth.room_id_for_secret(secret)
    relay_url = "ws://127.0.0.1:#{port}/r/#{room_id}"

    parent = self()

    mock_phone =
      spawn_link(fn ->
        {:ok, rpid} =
          RelayClient.start_link(
            owner: self(),
            relay_url: relay_url,
            secret: secret,
            hello: %{
              "t" => "hello",
              "role" => "host",
              "hostId" => "diag-android-test",
              "name" => "Test Phone (Phone)",
              "hostInstanceId" => Auth.random_uuid(),
              "replaceExisting" => true
            },
            reconnect: false
          )

        loop = fn f, buffers ->
          receive do
            {:relay_connected, ^rpid} ->
              send(parent, :mock_phone_ready)
              f.(f, buffers)

            {:relay_frame, ^rpid, env} ->
              next_buffers =
                case Frame.decode_envelope(env) do
                  {:ok, cid, inner} when cid > 0 ->
                    case Frame.decode_frame(inner) do
                      {:ok, {:stream_open, sid, "diag"}} ->
                        payload =
                          Jason.encode!(%{
                            "ok" => true,
                            "appVersion" => "0.10.20",
                            "device" => "Xiaomi Test",
                            "logs" => []
                          }) <> "\n"

                        RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_open_ok(sid)))
                        RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_data(sid, payload)))
                        RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_half_close(sid)))
                        RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_close(sid)))
                        buffers

                      {:ok, {:stream_open, sid, "phone-use"}} ->
                        if allow_phone_use do
                          RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_open_ok(sid)))
                          Map.put(buffers, {cid, sid}, "")
                        else
                          RelayClient.send_binary(
                            rpid,
                            Frame.encode_envelope(
                              cid,
                              Frame.encode_stream_error(sid, "remote phone-use is turned off")
                            )
                          )

                          buffers
                        end

                      {:ok, {:stream_data, sid, chunk}} ->
                        case Map.get(buffers, {cid, sid}) do
                          nil ->
                            buffers

                          acc ->
                            next = acc <> chunk

                            if String.contains?(next, "\n") do
                              reply_phone_use(rpid, cid, sid, next)
                              Map.delete(buffers, {cid, sid})
                            else
                              Map.put(buffers, {cid, sid}, next)
                            end
                        end

                      {:ok, {:stream_half_close, sid}} ->
                        case Map.pop(buffers, {cid, sid}) do
                          {nil, _} ->
                            buffers

                          {acc, rest} ->
                            reply_phone_use(rpid, cid, sid, acc)
                            rest
                        end

                      _ ->
                        buffers
                    end

                  _ ->
                    buffers
                end

              f.(f, next_buffers)

            :stop ->
              RelayClient.close(rpid)
          end
        end

        loop.(loop, %{})
      end)

    on_exit(fn -> send(mock_phone, :stop) end)
    assert_receive :mock_phone_ready, 3_000
    {relay_url, secret}
  end

  defp reply_phone_use(rpid, cid, sid, raw) do
    req = Jason.decode!(String.trim(raw))

    resp =
      case req["action"] do
        "observe" ->
          %{
            "ok" => true,
            "snapshot" => "s1_test",
            "package" => "com.miui.home",
            "screen" => "1080x2400",
            "nodes" => [
              %{
                "id" => 1,
                "class" => "TextView",
                "text" => "微信",
                "actions" => ["click"],
                "bounds" => [0.1, 0.2, 0.3, 0.4]
              }
            ]
          }

        "click" ->
          %{"ok" => true, "clicked" => req["id"], "snapshot" => req["snapshot"]}

        other ->
          %{"ok" => true, "echo" => other}
      end

    payload = Jason.encode!(resp) <> "\n"
    RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_data(sid, payload)))
    RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_half_close(sid)))
    RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_close(sid)))
  end

  defp unix_rpc(socket_path, payload) do
    {:ok, sock} =
      :gen_tcp.connect({:local, String.to_charlist(socket_path)}, 0, [
        :binary,
        active: false,
        packet: :line
      ])

    try do
      :ok = :gen_tcp.send(sock, Jason.encode!(payload) <> "\n")
      {:ok, line} = :gen_tcp.recv(sock, 0, 5_000)
      Jason.decode!(String.trim(line))
    after
      :gen_tcp.close(sock)
    end
  end

  test "PhoneUseClient executes observe and click over Relay phone-use stream" do
    {relay_url, secret} = start_relay_and_mock_phone()

    assert {:ok, %{host_id: "diag-android-test", data: obs}} =
             PhoneUseClient.call([relay_url: relay_url, secret: secret], %{"action" => "observe"})

    assert obs["ok"] == true
    assert obs["snapshot"] == "s1_test"
    assert obs["package"] == "com.miui.home"

    assert {:ok, %{host_id: "diag-android-test", data: clicked}} =
             PhoneUseClient.call(
               [relay_url: relay_url, secret: secret],
               %{"action" => "click", "id" => 1, "snapshot" => "s1_test"}
             )

    assert clicked["ok"] == true
    assert clicked["clicked"] == 1
  end

  test "PhoneUseClient surfaces stream_error when phone-use is turned off" do
    {relay_url, secret} = start_relay_and_mock_phone(allow_phone_use: false)

    assert {:error, reason} =
             PhoneUseClient.call([relay_url: relay_url, secret: secret], %{"action" => "observe"})

    assert reason =~ "turned off"
  end

  test "CliDaemon serves warm phone-use, diag, and concurrent calls over local Unix socket" do
    {relay_url, secret} = start_relay_and_mock_phone()
    sock_path = Path.join(System.tmp_dir!(), "tb-cli-test-#{:erlang.unique_integer([:positive])}.sock")

    {:ok, daemon_pid} =
      CliDaemon.start_link(
        socket_path: sock_path,
        relay_url: relay_url,
        secret: secret,
        reconnect: false
      )

    on_exit(fn ->
      if Process.alive?(daemon_pid), do: GenServer.stop(daemon_pid)
      File.rm(sock_path)
    end)

    # Wait briefly for observer to discover diag-android-test
    Process.sleep(150)

    ping = unix_rpc(sock_path, %{"cmd" => "ping"})
    assert ping["ok"] == true
    assert ping["phone_host"] == "diag-android-test"

    # Execute observe + diag + concurrent click over warm daemon socket
    obs = unix_rpc(sock_path, %{"cmd" => "phone", "req" => %{"action" => "observe"}})
    assert obs["ok"] == true
    assert obs["_host_id"] == "diag-android-test"
    assert obs["snapshot"] == "s1_test"

    diag = unix_rpc(sock_path, %{"cmd" => "diag"})
    assert diag["ok"] == true
    assert diag["appVersion"] == "0.10.20"

    tasks =
      for id <- 1..4 do
        Task.async(fn ->
          unix_rpc(sock_path, %{
            "cmd" => "phone",
            "req" => %{"action" => "click", "id" => id, "snapshot" => "s1_test"}
          })
        end)
      end

    results = Enum.map(tasks, &Task.await(&1, 5_000))
    assert Enum.map(results, & &1["clicked"]) == [1, 2, 3, 4]
  end
end
