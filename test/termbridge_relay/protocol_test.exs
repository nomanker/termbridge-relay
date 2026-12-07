defmodule TermbridgeRelay.ProtocolTest do
  use ExUnit.Case, async: true

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Protocol.{Auth, CloseCode, Frame, Topology}

  describe "Frame & Envelope" do
    test "round-trips control, pty_out, pty_in, pty_resize frames" do
      ctrl = Frame.encode_control(%{"t" => "hello", "role" => "host", "hostId" => "mac"})
      assert {:ok, {:control, %{"t" => "hello", "role" => "host", "hostId" => "mac"}}} =
               Frame.decode_frame(ctrl)

      pty_out = Frame.encode_pty_out(42, <<1, 2, 3, "hi">>)
      assert {:ok, {:pty_out, 42, <<1, 2, 3, "hi">>}} = Frame.decode_frame(pty_out)

      pty_in = Frame.encode_pty_in(7, "ls\r")
      assert {:ok, {:pty_in, 7, "ls\r"}} = Frame.decode_frame(pty_in)

      resize = Frame.encode_pty_resize(7, 120, 40)
      assert {:ok, {:pty_resize, 7, 120, 40}} = Frame.decode_frame(resize)
    end

    test "round-trips relay envelope with big-endian u32 client_id" do
      frame = Frame.encode_pty_out(1, "abc")
      env = Frame.encode_envelope(0x12345678, frame)
      assert <<0x12, 0x34, 0x56, 0x78, ^frame::binary>> = env
      assert {:ok, 0x12345678, ^frame} = Frame.decode_envelope(env)
    end

    test "rejects malformed frames and envelopes" do
      assert {:error, _} = Frame.decode_frame(<<>>)
      assert {:error, _} = Frame.decode_frame(<<99, 1, 2>>)
      assert {:error, _} = Frame.decode_envelope(<<1, 2, 3>>)
      assert {:error, _} = Frame.decode_envelope(<<0, 0, 0, 1>>)
    end

    test "accepts msgpackr undefined extension (ext type 0) for optional hello fields" do
      undef = Msgpax.Ext.new(0, <<0>>)

      assert {:ok, hello} =
               Frame.validate_hello(%{
                 "t" => "hello",
                 "role" => "host",
                 "hostId" => "mac-1",
                 "name" => undef,
                 "wantsHosts" => undef,
                 "wantsTopology" => true,
                 "replaceExisting" => undef,
                 "hostInstanceId" => undef,
                 "clientInstanceId" => undef
               })

      assert hello.replace_existing == true
      assert hello.wants_topology == true
      assert hello.name == nil
    end
  end

  describe "Auth" do
    test "generates valid 43-char base64url secrets and matching room_id" do
      secret = Auth.generate_secret()
      assert byte_size(secret) == 43
      assert String.starts_with?(Auth.pairing_code(secret), "tb1_")

      room_id = Auth.room_id_for_secret(secret)
      assert Auth.valid_room_id?(room_id)
      assert Auth.room_matches_secret?(room_id, secret)
      assert Auth.room_matches_secret?(String.upcase(room_id), secret)
      refute Auth.room_matches_secret?(room_id, secret <> "x")
      refute Auth.room_matches_secret?(room_id, "too-short")
    end

    test "verifies HMAC-SHA256 challenge responses" do
      secret = "termbridge-test-secret-with-32-characters"
      nonce = Auth.generate_nonce()
      assert byte_size(nonce) == 64

      mac = Auth.hmac_hex(secret, nonce)
      assert Auth.verify_mac?(secret, nonce, mac)
      refute Auth.verify_mac?(secret, nonce, Auth.hmac_hex("other-secret", nonce))
      refute Auth.verify_mac?(secret, nonce, "not-hex")
      refute Auth.verify_mac?(secret, nonce, "")
    end
  end

  describe "CloseCode" do
    test "truncates UTF-8 close reasons to <= 123 bytes without splitting codepoints" do
      short = "host disconnected"
      assert CloseCode.truncate_reason(short) == short

      long_cn = String.duplicate("中", 60)
      truncated = CloseCode.truncate_reason(long_cn)
      assert byte_size(truncated) <= 123
      assert String.valid?(truncated)
      assert String.ends_with?(truncated, "…")
    end
  end

  describe "Topology" do
    test "groups client sockets, strips control labels, and bounds to 128 nodes" do
      peers =
        for n <- 0..179 do
          %{id: "client:#{n}", role: "client", name: "Phone"}
        end ++
          [
            %{id: "client:self", role: "client", name: "This\nMac"},
            %{id: "client:self", role: "client", name: "same app"},
            %{id: "host:target", role: "host", host_id: "target", name: "Office"}
          ]

      value =
        Topology.build(%{
          relay_id: "relay:one",
          relay_name: "Relay",
          self_node_id: "client:self",
          selected_host_id: "target",
          peers: peers
        })

      assert value["t"] == "relay_topology"
      assert length(value["nodes"]) == 128
      assert length(value["edges"]) == 127
      assert value["truncated"] == true
      assert Enum.at(value["nodes"], 1) == %{"id" => "client:self", "role" => "client", "name" => "This Mac", "connections" => 2}
      assert Enum.at(value["nodes"], 2)["id"] == "host:target"
      assert Enum.all?(value["edges"], &(&1["to"] == "relay:one" and &1["from"] != &1["to"]))
    end

    test "empty relay has only its own node and no edges" do
      value =
        Topology.build(%{
          relay_id: "relay:one",
          relay_name: "Relay",
          self_node_id: "relay:one",
          peers: []
        })

      assert hd(value["nodes"])["id"] == "relay:one"
      assert value["edges"] == []
      assert value["truncated"] == false
      refute Map.has_key?(value, "selectedHostId")
    end
  end

  describe "Relay display name" do
    test "prefers explicit name and formats OS + hostname otherwise" do
      assert Config.resolve_relay_display_name("HK Edge", {:unix, :linux}, "box") == "HK Edge"
      assert Config.resolve_relay_display_name(nil, {:unix, :darwin}, "mac-mini.local") == "macOS · mac-mini"
      assert Config.resolve_relay_display_name("", {:unix, :linux}, "ecs-01") == "Linux · ecs-01"
      assert Config.resolve_relay_display_name(nil, {:unix, :linux}, "") == "Linux Relay"
    end
  end
end
