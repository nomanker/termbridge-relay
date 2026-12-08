defmodule TermbridgeRelay.DiagClientTest do
  use ExUnit.Case, async: false

  alias TermbridgeRelay.Herdr.DiagClient
  alias TermbridgeRelay.Protocol.{Auth, Frame}
  alias TermbridgeRelay.Transport.RelayClient

  test "DiagClient discovers an online diag-* host and fetches sanitized JSON logs" do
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

    # Mock phone diag host registered as diag-android-test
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
              "name" => "Test Phone (诊断)",
              "hostInstanceId" => Auth.random_uuid(),
              "replaceExisting" => true
            },
            reconnect: false
          )

        loop = fn f ->
          receive do
            {:relay_connected, ^rpid} ->
              send(parent, :mock_phone_ready)
              f.(f)

            {:relay_frame, ^rpid, env} ->
              case Frame.decode_envelope(env) do
                {:ok, cid, inner} when cid > 0 ->
                  case Frame.decode_frame(inner) do
                    {:ok, {:stream_open, sid, "diag"}} ->
                      payload =
                        Jason.encode!(%{
                          "ok" => true,
                          "appVersion" => "0.8.0",
                          "device" => "Xiaomi Test",
                          "logs" => [%{"time" => "19:35:00.000", "level" => "I", "tag" => "APP", "msg" => "ok"}]
                        }) <> "\n"

                      RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_open_ok(sid)))
                      RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_data(sid, payload)))
                      RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_half_close(sid)))
                      RelayClient.send_binary(rpid, Frame.encode_envelope(cid, Frame.encode_stream_close(sid)))

                    _ ->
                      :ok
                  end

                _ ->
                  :ok
              end

              f.(f)

            :stop ->
              RelayClient.close(rpid)
          end
        end

        loop.(loop)
      end)

    on_exit(fn -> send(mock_phone, :stop) end)
    assert_receive :mock_phone_ready, 3_000

    assert {:ok, %{host_id: "diag-android-test", data: data}} =
             DiagClient.fetch(relay_url: relay_url, secret: secret)

    assert data["ok"] == true
    assert data["appVersion"] == "0.8.0"
    assert length(data["logs"]) == 1
  end
end
