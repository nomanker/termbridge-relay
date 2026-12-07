defmodule TermbridgeRelay.Protocol.Topology do
  @moduledoc """
  Builds `relay_topology` control snapshots matching `packages/protocol/src/topology.ts`.
  """

  @max_peers 127
  @max_connections 1_000_000
  @max_name_len 96

  @type peer_input :: %{
          required(:id) => String.t(),
          required(:role) => String.t(),
          required(:name) => String.t(),
          optional(:host_id) => String.t() | nil
        }

  @spec build(%{
          required(:relay_id) => String.t(),
          required(:relay_name) => String.t(),
          required(:self_node_id) => String.t(),
          optional(:selected_host_id) => String.t() | nil,
          required(:peers) => [peer_input()]
        }) :: map()
  def build(input) do
    relay_id = input.relay_id
    relay_name = sanitize_name(input.relay_name)
    self_node_id = input.self_node_id
    selected_host_id = Map.get(input, :selected_host_id)

    grouped =
      Enum.reduce(input.peers, %{}, fn peer, acc ->
        case Map.get(acc, peer.id) do
          nil ->
            node =
              %{
                "id" => peer.id,
                "role" => peer.role,
                "name" => sanitize_name(peer.name),
                "connections" => 1
              }
              |> maybe_put_host_id(Map.get(peer, :host_id))

            Map.put(acc, peer.id, node)

          existing ->
            updated = %{existing | "connections" => min(existing["connections"] + 1, @max_connections)}
            Map.put(acc, peer.id, updated)
        end
      end)

    peers =
      grouped
      |> Map.values()
      |> Enum.sort_by(fn node ->
        {priority(node, self_node_id, selected_host_id), node["id"]}
      end)
      |> Enum.take(@max_peers)

    relay_node = %{
      "id" => relay_id,
      "role" => "relay",
      "name" => relay_name,
      "connections" => 1
    }

    edges = Enum.map(peers, fn peer -> %{"from" => peer["id"], "to" => relay_id} end)

    %{
      "t" => "relay_topology",
      "relayId" => relay_id,
      "selfNodeId" => self_node_id,
      # Encode Unix ms as IEEE-754 float64 (matching JS msgpackr's Date.now()
      # encoding). Msgpack uint64 (> 2^32-1) unpacks as JS BigInt in msgpackr,
      # which fails Zod's `z.number().int()` validation on Node/TS clients.
      "generatedAt" => System.system_time(:millisecond) * 1.0,
      "nodes" => [relay_node | peers],
      "edges" => edges,
      "truncated" => map_size(grouped) > length(peers)
    }
    |> maybe_put_selected_host_id(selected_host_id)
  end

  @spec sanitize_name(String.t() | nil) :: String.t()
  def sanitize_name(nil), do: ""

  def sanitize_name(text) when is_binary(text) do
    text
    |> String.replace(~r/[\x00-\x1f\x7f]/u, " ")
    |> String.slice(0, @max_name_len)
  end

  defp priority(%{"id" => id}, self_node_id, _selected_host_id) when id == self_node_id, do: 0

  defp priority(%{"role" => "host", "hostId" => host_id}, _self, selected_host_id)
       when is_binary(selected_host_id) and host_id == selected_host_id,
       do: 1

  defp priority(%{"role" => "host"}, _self, _selected_host_id), do: 2
  defp priority(_node, _self, _selected_host_id), do: 3

  defp maybe_put_host_id(map, nil), do: map
  defp maybe_put_host_id(map, host_id), do: Map.put(map, "hostId", host_id)

  defp maybe_put_selected_host_id(map, nil), do: map
  defp maybe_put_selected_host_id(map, host_id), do: Map.put(map, "selectedHostId", host_id)
end
