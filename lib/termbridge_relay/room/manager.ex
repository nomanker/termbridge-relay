defmodule TermbridgeRelay.Room.Manager do
  @moduledoc """
  Manages dynamically supervised per-tenant room processes.
  """

  alias TermbridgeRelay.Config
  alias TermbridgeRelay.Room.Server

  @registry TermbridgeRelay.RoomRegistry
  @supervisor TermbridgeRelay.RoomSupervisor

  @spec get_or_start(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def get_or_start(room_id, opts \\ []) when is_binary(room_id) do
    case lookup(room_id) do
      {:ok, pid} ->
        {:ok, pid}

      :error ->
        child_opts = Keyword.put(opts, :room_id, room_id)

        case DynamicSupervisor.start_child(@supervisor, {Server, child_opts}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @spec lookup(String.t()) :: {:ok, pid()} | :error
  def lookup(room_id) when is_binary(room_id) do
    case Registry.lookup(@registry, room_id) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end

  @spec list_rooms() :: [map()]
  def list_rooms do
    Registry.select(@registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.reduce([], fn {_room_id, pid}, acc ->
      try do
        [Server.stats(pid) | acc]
      catch
        :exit, _ -> acc
      end
    end)
    |> Enum.sort_by(& &1["room_id"])
  end

  @spec kick_room(String.t(), String.t()) :: :ok | :not_found
  def kick_room(room_id, reason \\ "tenant access revoked") when is_binary(room_id) do
    case lookup(room_id) do
      {:ok, pid} ->
        try do
          Server.kick(pid, reason)
        catch
          :exit, _ -> :ok
        end

      :error ->
        :not_found
    end
  end

  @spec global_stats() :: map()
  def global_stats do
    rooms = list_rooms()

    %{
      "tenant_mode" => Atom.to_string(Config.tenant_mode()),
      "relay_id" => Config.relay_id(),
      "relay_name" => Config.relay_display_name(),
      "active_rooms" => length(rooms),
      "total_hosts" => Enum.reduce(rooms, 0, &(&1["host_count"] + &2)),
      "total_clients" => Enum.reduce(rooms, 0, &(&1["client_count"] + &2)),
      "total_observers" => Enum.reduce(rooms, 0, &(&1["observer_count"] + &2)),
      "bytes_host_to_client" => Enum.reduce(rooms, 0, &(&1["bytes_host_to_client"] + &2)),
      "bytes_client_to_host" => Enum.reduce(rooms, 0, &(&1["bytes_client_to_host"] + &2))
    }
  end
end
