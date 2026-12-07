defmodule TermbridgeRelay.Room.Server do
  @moduledoc """
  Isolated GenServer coordinating a single Termbridge room (one tenant or the
  private root room).

  Control-plane state (host registration, client assignment, host roster
  updates, topology snapshots, and process monitors) lives inside this process.

  Hot-path data forwarding bypasses this GenServer completely:
    * Client sockets hold the target Host `pid` directly.
    * Host sockets look up client `pid`s in this room's read-concurrent `:ets` table.
    * Traffic byte counters are tracked in lock-free `:atomics`.
  """

  use GenServer, restart: :temporary
  require Logger

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Protocol.{Auth, CloseCode, Frame, Topology}
  alias TermbridgeRelay.Tenants.Policy

  @max_u32 0xFFFFFFFF

  # --- Public API ---

  def start_link(opts) do
    room_id = Keyword.fetch!(opts, :room_id)
    GenServer.start_link(__MODULE__, opts, name: via(room_id))
  end

  def via(room_id) do
    {:via, Registry, {TermbridgeRelay.RoomRegistry, room_id}}
  end

  @spec register_host(pid(), pid(), map(), Policy.t()) ::
          {:ok, map()} | {:error, integer(), String.t()}
  def register_host(room_pid, socket_pid, hello, quotas) do
    GenServer.call(room_pid, {:register_host, socket_pid, hello, quotas})
  end

  @spec register_client(pid(), pid(), map(), Policy.t()) ::
          {:ok, map()} | {:error, integer(), String.t()}
  def register_client(room_pid, socket_pid, hello, quotas) do
    GenServer.call(room_pid, {:register_client, socket_pid, hello, quotas})
  end

  @spec stats(pid()) :: map()
  def stats(room_pid) do
    GenServer.call(room_pid, :stats)
  end

  @spec kick(pid(), String.t()) :: :ok
  def kick(room_pid, reason) do
    GenServer.call(room_pid, {:kick, reason})
  end

  @doc """
  Fast direct lookup used by Host WebSocket processes on the hot path.
  """
  @spec lookup_client(:ets.tid(), String.t(), non_neg_integer()) :: {:ok, pid()} | :error
  def lookup_client(routes_ets, host_id, client_id) do
    case :ets.lookup(routes_ets, {:client, host_id, client_id}) do
      [{{:client, ^host_id, ^client_id}, pid}] -> {:ok, pid}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc """
  Records forwarded bytes atomically (slot 1 = host->client, slot 2 = client->host).
  """
  @spec record_bytes(:atomics.atomics_ref(), 1 | 2, non_neg_integer()) :: :ok
  def record_bytes(atomics, slot, bytes) when bytes > 0 do
    :atomics.add(atomics, slot, bytes)
  end

  def record_bytes(_atomics, _slot, _bytes), do: :ok

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    room_id = Keyword.fetch!(opts, :room_id)
    routes_ets = :ets.new(:termbridge_room_routes, [:set, :public, {:read_concurrency, true}])
    atomics = :atomics.new(2, signed: false)

    state = %{
      room_id: room_id,
      relay_id: Keyword.get(opts, :relay_id, Config.relay_id()),
      relay_name: Keyword.get(opts, :relay_name, Config.relay_display_name()),
      routes_ets: routes_ets,
      atomics: atomics,
      hosts: %{},
      observers: %{},
      pid_index: %{},
      topology_timer: nil,
      idle_timer: nil,
      started_at: System.system_time(:millisecond)
    }

    :telemetry.execute(
      [:termbridge_relay, :room, :start],
      %{count: 1},
      %{room_id: room_id}
    )

    {:ok, state}
  end

  @impl true
  def handle_call({:register_host, pid, hello, %Policy{} = quotas}, _from, state) do
    state = cancel_idle_timer(state)
    host_id = hello.host_id
    registered = Map.get(state.hosts, host_id)

    same_instance? =
      registered != nil and hello.host_instance_id != nil and
        registered.instance_id == hello.host_instance_id

    cond do
      hello.replace_existing == false and registered != nil and not same_instance? ->
        {:reply, {:error, CloseCode.replaced(), "host already registered"}, state}

      registered == nil and map_size(state.hosts) >= quotas.max_hosts ->
        {:reply, {:error, CloseCode.quota_exceeded(), "room host limit reached"}, state}

      true ->
        state =
          if registered do
            retire_host(state, host_id, registered, CloseCode.replaced(), "replaced by a new registration", "host reconnected")
          else
            state
          end

        mon_ref = Process.monitor(pid)
        display_name = hello.name || host_id

        host_entry = %{
          pid: pid,
          mon_ref: mon_ref,
          host_id: host_id,
          name: display_name,
          instance_id: hello.host_instance_id,
          wants_topology: hello.wants_topology,
          clients: %{},
          next_client_id: 1
        }

        state =
          state
          |> put_in([:hosts, host_id], host_entry)
          |> put_in([:pid_index, pid], {:host, host_id})

        broadcast_host_lists(state)
        state = schedule_topology(state)

        Logger.info("[relay] room=#{short_room(state.room_id)} host registered: #{host_id}")

        initial_frames = [
          {:binary, Frame.encode_envelope(0, Frame.encode_control(%{"t" => "host_register_ok"}))}
        ]

        {:reply,
         {:ok,
          %{
            mode: :host,
            host_id: host_id,
            routes_ets: state.routes_ets,
            atomics: state.atomics,
            initial_frames: initial_frames
          }}, state}
    end
  end

  def handle_call({:register_client, pid, hello, %Policy{} = quotas}, _from, state) do
    state = cancel_idle_timer(state)

    if total_clients(state) >= quotas.max_clients do
      {:reply, {:error, CloseCode.quota_exceeded(), "room client limit reached"}, state}
    else
      register_client_within_quota(pid, hello, state)
    end
  end

  def handle_call(:stats, _from, state) do
    reply = %{
      "room_id" => state.room_id,
      "host_count" => map_size(state.hosts),
      "client_count" => total_routed_clients(state),
      "observer_count" => map_size(state.observers),
      "hosts" =>
        state.hosts
        |> Map.values()
        |> Enum.map(fn h ->
          %{
            "host_id" => h.host_id,
            "name" => h.name,
            "client_count" => map_size(h.clients)
          }
        end)
        |> Enum.sort_by(& &1["host_id"]),
      "bytes_host_to_client" => :atomics.get(state.atomics, 1),
      "bytes_client_to_host" => :atomics.get(state.atomics, 2),
      "started_at" => state.started_at
    }

    {:reply, reply, state}
  end

  def handle_call({:kick, reason}, _from, state) do
    Enum.each(state.hosts, fn {_host_id, host} ->
      Enum.each(host.clients, fn {_cid, client} ->
        send(client.pid, {:relay_error_close, CloseCode.tenant_revoked(), reason})
      end)

      send(host.pid, {:relay_error_close, CloseCode.tenant_revoked(), reason})
    end)

    Enum.each(state.observers, fn {obs_pid, _obs} ->
      send(obs_pid, {:relay_error_close, CloseCode.tenant_revoked(), reason})
    end)

    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    state =
      case Map.pop(state.pid_index, pid) do
        {nil, _pid_index} ->
          state

        {{:host, host_id}, pid_index} ->
          state = %{state | pid_index: pid_index}

          case Map.get(state.hosts, host_id) do
            %{pid: ^pid} = host ->
              state =
                retire_host_clients(state, host_id, host, CloseCode.host_gone(), "host disconnected")

              state = %{state | hosts: Map.delete(state.hosts, host_id)}
              broadcast_host_lists(state)
              Logger.info("[relay] room=#{short_room(state.room_id)} host gone: #{host_id}")
              schedule_topology(state)

            _ ->
              state
          end

        {{:client, host_id, client_id}, pid_index} ->
          state = %{state | pid_index: pid_index}
          :ets.delete(state.routes_ets, {:client, host_id, client_id})

          case Map.get(state.hosts, host_id) do
            nil ->
              state

            host ->
              case Map.pop(host.clients, client_id) do
                {nil, _} ->
                  state

                {%{pid: ^pid}, remaining_clients} ->
                  send(
                    host.pid,
                    {:relay_send,
                     Frame.encode_envelope(
                       client_id,
                       Frame.encode_control(%{"t" => "client_disconnect"})
                     )}
                  )

                  state = put_in(state, [:hosts, host_id, :clients], remaining_clients)
                  schedule_topology(state)

                _ ->
                  state
              end
          end

        {:observer, pid_index} ->
          state = %{state | pid_index: pid_index, observers: Map.delete(state.observers, pid)}
          schedule_topology(state)
      end

    state = maybe_schedule_idle_stop(state)
    {:noreply, state}
  end

  def handle_info(:broadcast_topology, state) do
    broadcast_topology_now(state)
    {:noreply, %{state | topology_timer: nil}}
  end

  def handle_info(:idle_timeout, state) do
    if map_size(state.hosts) == 0 and map_size(state.observers) == 0 do
      {:stop, :normal, state}
    else
      {:noreply, %{state | idle_timer: nil}}
    end
  end

  @impl true
  def terminate(_reason, state) do
    :telemetry.execute(
      [:termbridge_relay, :room, :stop],
      %{
        bytes_host_to_client: :atomics.get(state.atomics, 1),
        bytes_client_to_host: :atomics.get(state.atomics, 2)
      },
      %{room_id: state.room_id}
    )

    :ok
  end

  # --- Internal Helpers ---

  defp register_client_within_quota(pid, hello, state) do
    # Read-only topology observer when no Host is online yet.
    if hello.wants_topology and hello.wants_hosts and hello.host_id == "" and
         map_size(state.hosts) == 0 do
      mon_ref = Process.monitor(pid)
      node_id = "client:" <> (hello.client_instance_id || Auth.random_uuid())

      observer = %{
        pid: pid,
        mon_ref: mon_ref,
        node_id: node_id,
        name: hello.name || "Topology observer",
        wants_hosts: true,
        wants_topology: true
      }

      state =
        state
        |> put_in([:observers, pid], observer)
        |> put_in([:pid_index, pid], :observer)
        |> schedule_topology()

      initial_frames = [{:binary, encode_host_list(state, "")}]

      {:reply,
       {:ok,
        %{
          mode: :observer,
          host_id: "",
          client_id: 0,
          routes_ets: state.routes_ets,
          atomics: state.atomics,
          initial_frames: initial_frames
        }}, state}
    else
      with {:ok, target_id} <- resolve_target_host_id(hello, state),
           {:ok, host} <- fetch_host(target_id, state) do
        {client_id, next_id} = allocate_client_id(host)
        mon_ref = Process.monitor(pid)
        node_id = "client:" <> (hello.client_instance_id || Auth.random_uuid())

        client_entry = %{
          pid: pid,
          mon_ref: mon_ref,
          client_id: client_id,
          node_id: node_id,
          name: hello.name || "Client",
          wants_hosts: hello.wants_hosts,
          wants_topology: hello.wants_topology
        }

        :ets.insert(state.routes_ets, {{:client, target_id, client_id}, pid})

        updated_host = %{
          host
          | clients: Map.put(host.clients, client_id, client_entry),
            next_client_id: next_id
        }

        state =
          state
          |> put_in([:hosts, target_id], updated_host)
          |> put_in([:pid_index, pid], {:client, target_id, client_id})
          |> schedule_topology()

        send(
          host.pid,
          {:relay_send,
           Frame.encode_envelope(client_id, Frame.encode_control(%{"t" => "client_connect"}))}
        )

        initial_frames =
          if hello.wants_hosts do
            [{:binary, encode_host_list(state, target_id)}]
          else
            []
          end

        {:reply,
         {:ok,
          %{
            mode: :client,
            host_id: target_id,
            host_pid: host.pid,
            client_id: client_id,
            routes_ets: state.routes_ets,
            atomics: state.atomics,
            initial_frames: initial_frames
          }}, state}
      else
        {:error, code, message} ->
          {:reply, {:error, code, message}, state}
      end
    end
  end

  defp resolve_target_host_id(%{host_id: target} = hello, state)
       when target in ["", "default", "-"] do
    ids = state.hosts |> Map.keys() |> Enum.sort()

    case ids do
      [] ->
        {:error, CloseCode.no_host_online(), "no host online"}

      [single] ->
        {:ok, single}

      [first | _] ->
        if hello.wants_hosts do
          {:ok, first}
        else
          {:error, CloseCode.ambiguous_host(),
           "multiple hosts: #{Enum.join(ids, ", ")} — pick one with @<id>"}
        end
    end
  end

  defp resolve_target_host_id(%{host_id: target}, _state), do: {:ok, target}

  defp fetch_host(target_id, state) do
    case Map.get(state.hosts, target_id) do
      nil -> {:error, CloseCode.host_not_found(), "host not found: #{target_id}"}
      host -> {:ok, host}
    end
  end

  defp allocate_client_id(host) do
    candidate = host.next_client_id
    id = find_unused_client_id(candidate, host.clients)
    next = if id >= @max_u32, do: 1, else: id + 1
    {id, next}
  end

  defp find_unused_client_id(candidate, clients) do
    c = if candidate <= 0 or candidate > @max_u32, do: 1, else: candidate
    if Map.has_key?(clients, c), do: find_unused_client_id(c + 1, clients), else: c
  end

  defp retire_host(state, host_id, host, host_code, host_reason, client_reason) do
    Process.demonitor(host.mon_ref, [:flush])
    state = retire_host_clients(state, host_id, host, CloseCode.host_gone(), client_reason)
    send(host.pid, {:relay_close, host_code, host_reason})

    %{
      state
      | hosts: Map.delete(state.hosts, host_id),
        pid_index: Map.delete(state.pid_index, host.pid)
    }
  end

  defp retire_host_clients(state, host_id, host, close_code, reason) do
    Enum.reduce(host.clients, state, fn {cid, client}, acc ->
      Process.demonitor(client.mon_ref, [:flush])
      :ets.delete(acc.routes_ets, {:client, host_id, cid})
      send(client.pid, {:relay_close, close_code, reason})
      %{acc | pid_index: Map.delete(acc.pid_index, client.pid)}
    end)
  end

  defp encode_host_list(state, selected_host_id) do
    hosts =
      state.hosts
      |> Map.values()
      |> Enum.sort_by(& &1.host_id)
      |> Enum.map(fn h -> %{"hostId" => h.host_id, "name" => h.name} end)

    msg =
      %{"t" => "host_list_result", "hosts" => hosts}
      |> then(fn m ->
        if is_nil(selected_host_id), do: m, else: Map.put(m, "selectedHostId", selected_host_id)
      end)

    Frame.encode_control(msg)
  end

  defp broadcast_host_lists(state) do
    Enum.each(state.hosts, fn {host_id, host} ->
      Enum.each(host.clients, fn {_cid, client} ->
        if client.wants_hosts do
          send(client.pid, {:relay_send, encode_host_list(state, host_id)})
        end
      end)
    end)

    Enum.each(state.observers, fn {obs_pid, obs} ->
      if obs.wants_hosts do
        send(obs_pid, {:relay_send, encode_host_list(state, "")})
      end
    end)
  end

  defp schedule_topology(%{topology_timer: ref} = state) when is_reference(ref), do: state

  defp schedule_topology(state) do
    ref = Process.send_after(self(), :broadcast_topology, Config.topology_debounce_ms())
    %{state | topology_timer: ref}
  end

  defp broadcast_topology_now(state) do
    peers = collect_topology_peers(state)

    Enum.each(state.hosts, fn {host_id, host} ->
      if host.wants_topology do
        msg =
          Topology.build(%{
            relay_id: state.relay_id,
            relay_name: state.relay_name,
            self_node_id: "host:" <> host_id,
            selected_host_id: nil,
            peers: peers
          })

        frame = Frame.encode_envelope(0, Frame.encode_control(msg))
        send(host.pid, {:relay_send, frame})
      end

      Enum.each(host.clients, fn {_cid, client} ->
        if client.wants_topology do
          msg =
            Topology.build(%{
              relay_id: state.relay_id,
              relay_name: state.relay_name,
              self_node_id: client.node_id,
              selected_host_id: host_id,
              peers: peers
            })

          send(client.pid, {:relay_send, Frame.encode_control(msg)})
        end
      end)
    end)

    Enum.each(state.observers, fn {obs_pid, obs} ->
      if obs.wants_topology do
        msg =
          Topology.build(%{
            relay_id: state.relay_id,
            relay_name: state.relay_name,
            self_node_id: obs.node_id,
            selected_host_id: nil,
            peers: peers
          })

        send(obs_pid, {:relay_send, Frame.encode_control(msg)})
      end
    end)
  end

  defp collect_topology_peers(state) do
    host_peers =
      Enum.flat_map(state.hosts, fn {host_id, host} ->
        h_node = %{id: "host:" <> host_id, role: "host", host_id: host_id, name: host.name}

        c_nodes =
          Enum.map(host.clients, fn {_cid, client} ->
            %{id: client.node_id, role: "client", name: client.name}
          end)

        [h_node | c_nodes]
      end)

    observer_peers =
      Enum.map(state.observers, fn {_pid, obs} ->
        %{id: obs.node_id, role: "client", name: obs.name}
      end)

    host_peers ++ observer_peers
  end

  defp total_routed_clients(state) do
    Enum.reduce(state.hosts, 0, fn {_id, host}, acc -> acc + map_size(host.clients) end)
  end

  defp total_clients(state) do
    total_routed_clients(state) + map_size(state.observers)
  end

  defp cancel_idle_timer(%{idle_timer: nil} = state), do: state

  defp cancel_idle_timer(%{idle_timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | idle_timer: nil}
  end

  defp maybe_schedule_idle_stop(state) do
    if map_size(state.hosts) == 0 and map_size(state.observers) == 0 and is_nil(state.idle_timer) do
      ref = Process.send_after(self(), :idle_timeout, Config.room_idle_timeout_ms())
      %{state | idle_timer: ref}
    else
      state
    end
  end

  defp short_room("private:" <> _ = id), do: id
  defp short_room(id) when byte_size(id) > 12, do: binary_part(id, 0, 12)
  defp short_room(id), do: id
end
