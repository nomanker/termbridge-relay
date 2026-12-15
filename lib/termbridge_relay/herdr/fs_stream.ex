defmodule TermbridgeRelay.Herdr.FsStream do
  @moduledoc """
  Handles `"fs"` tunnel streams for fast remote file system browsing,
  bounded subdirectory search, and lightweight file preview.

  Wire format (same smart framing as `"herdr-smart"` and `"agent-chat"`):
  1. Client sends one JSON line + `stream_half_close`:
     - `{"action":"list","path":"~","show_hidden":false,"sort":"name"|"mtime","gzip":true}`
     - `{"action":"search","path":"~/workspace","query":"main","show_hidden":false,"gzip":true}`
     - `{"action":"preview","path":"/Users/.../a.swift","max_bytes":131072,"gzip":true}`
  2. Host replies with a JSON header line `{"ok":true,"gzip":true|false,"size":N}\\n`
     followed by the UTF-8 JSON body (gzip-compressed if requested).
     All paths pass through `DownloadStream.private_path?/1` so keys, credentials,
     `.env`, `.ssh`, keychains, and relay configs are strictly blocked.
  """

  use GenServer

  alias TermbridgeRelay.Herdr.DownloadStream

  @max_req_bytes 8_192
  @max_list_entries 500
  @max_search_results 100
  @max_search_depth 4
  @max_search_visited 3_000
  @default_preview_bytes 128 * 1024
  @max_preview_bytes 512 * 1024
  @max_inline_image_bytes 1_500_000
  @chunk_size 65_536

  @skip_search_dirs MapSet.new([
                      ".git",
                      "node_modules",
                      "_build",
                      "deps",
                      "build",
                      "dist",
                      "target",
                      ".build",
                      "DerivedData",
                      ".gradle",
                      ".dart_tool",
                      "__pycache__",
                      ".venv",
                      "venv",
                      "Pods",
                      ".next",
                      ".nuxt"
                    ])

  @image_exts MapSet.new([".png", ".jpg", ".jpeg", ".webp", ".gif"])

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       owner: Keyword.fetch!(opts, :owner),
       stream_key: Keyword.fetch!(opts, :stream_key),
       buf: <<>>,
       processed: false,
       too_large: false
     }}
  end

  @impl true
  def handle_cast({:write, _data}, %{processed: true} = state), do: {:noreply, state}
  def handle_cast({:write, _data}, %{too_large: true} = state), do: {:noreply, state}

  def handle_cast({:write, data}, state) when is_binary(data) do
    next = state.buf <> data

    cond do
      byte_size(next) > @max_req_bytes ->
        reply_json_and_stop(%{state | buf: <<>>, processed: true, too_large: true}, %{"ok" => false, "error" => "fs request too large"}, false)

      String.contains?(next, "\n") ->
        [line | _] = String.split(next, "\n", parts: 2)
        process_line(%{state | buf: <<>>, processed: true}, String.trim(line))

      true ->
        {:noreply, %{state | buf: next}}
    end
  end

  def handle_cast(:half_close, %{processed: true} = state), do: {:noreply, state}

  def handle_cast(:half_close, %{too_large: true} = state) do
    reply_json_and_stop(%{state | processed: true}, %{"ok" => false, "error" => "fs request too large"}, false)
  end

  def handle_cast(:half_close, state) do
    line = state.buf |> String.trim() |> String.split("\n") |> List.first() || ""
    process_line(%{state | buf: <<>>, processed: true}, line)
  end

  def handle_cast(:close, state) do
    {:stop, :normal, state}
  end

  defp process_line(state, line) do
    case Jason.decode(line) do
      {:ok, %{"action" => action} = req} when is_binary(action) ->
        gzip? = Map.get(req, "gzip", true) == true

        resp =
          try do
            dispatch(action, req)
          rescue
            e ->
              %{"ok" => false, "error" => "fs error: #{Exception.message(e)}"}
          end

        reply_json_and_stop(state, resp, gzip?)

      _ ->
        reply_json_and_stop(
          state,
          %{"ok" => false, "error" => "invalid fs request (expected JSON with action)"},
          false
        )
    end
  end

  # --- Public testable handlers ---

  @doc false
  def dispatch("list", req) do
    raw_path = Map.get(req, "path") || "~"
    show_hidden? = Map.get(req, "show_hidden", false) == true
    sort = Map.get(req, "sort", "name")
    list_dir(raw_path, show_hidden: show_hidden?, sort: sort)
  end

  def dispatch("search", req) do
    raw_path = Map.get(req, "path") || "~"
    query = (Map.get(req, "query") || "") |> to_string() |> String.trim()
    show_hidden? = Map.get(req, "show_hidden", false) == true
    search_dir(raw_path, query, show_hidden: show_hidden?)
  end

  def dispatch("preview", req) do
    raw_path = Map.get(req, "path") || ""

    max_bytes =
      case Map.get(req, "max_bytes") do
        n when is_integer(n) and n > 0 -> min(n, @max_preview_bytes)
        _ -> @default_preview_bytes
      end

    preview_file(raw_path, max_bytes: max_bytes)
  end

  def dispatch(other, _req) do
    %{"ok" => false, "error" => "unsupported fs action: #{other}"}
  end

  @doc false
  def list_dir(raw_path, opts \\ []) do
    show_hidden? = Keyword.get(opts, :show_hidden, false)
    sort = Keyword.get(opts, :sort, "name")
    home = System.user_home!() |> Path.expand()

    target =
      case String.trim(to_string(raw_path)) do
        "" -> home
        p -> Path.expand(p)
      end

    with {:ok, real_dir} <- resolve_existing_dir(target),
         :ok <- check_not_private_dir(real_dir),
         {:ok, names} <- File.ls(real_dir) do
      filtered =
        if show_hidden? do
          names
        else
          Enum.reject(names, &String.starts_with?(&1, "."))
        end

      all_entries =
        filtered
        |> Enum.reduce([], fn name, acc ->
          full = Path.join(real_dir, name)
          is_private = DownloadStream.private_path?(full)

          case File.stat(full, time: :posix) do
            {:ok, stat} ->
              entry = %{
                "name" => name,
                "path" => full,
                "is_dir" => stat.type == :directory,
                "size" => if(stat.type == :directory, do: 0, else: stat.size),
                "mtime" => stat.mtime,
                "hidden" => String.starts_with?(name, "."),
                "private" => is_private
              }

              [entry | acc]

            {:error, _} ->
              acc
          end
        end)
        |> sort_entries(sort)

      total = length(all_entries)
      truncated = total > @max_list_entries
      entries = Enum.take(all_entries, @max_list_entries)
      parent = if real_dir == "/", do: nil, else: Path.dirname(real_dir)

      %{
        "ok" => true,
        "path" => real_dir,
        "home" => home,
        "parent" => parent,
        "total" => total,
        "truncated" => truncated,
        "shortcuts" => build_shortcuts(home),
        "entries" => entries
      }
    else
      {:error, reason} when is_binary(reason) -> %{"ok" => false, "error" => reason}
      {:error, :enoent} -> %{"ok" => false, "error" => "目录不存在"}
      {:error, :eacces} -> %{"ok" => false, "error" => "没有访问该目录的权限"}
      {:error, reason} -> %{"ok" => false, "error" => "读取目录失败: #{inspect(reason)}"}
    end
  end

  @doc false
  def search_dir(raw_path, query, opts \\ []) do
    show_hidden? = Keyword.get(opts, :show_hidden, false)
    home = System.user_home!() |> Path.expand()

    if query == "" do
      %{"ok" => false, "error" => "搜索关键字不能为空"}
    else
      target =
        case String.trim(to_string(raw_path)) do
          "" -> home
          p -> Path.expand(p)
        end

      with {:ok, real_dir} <- resolve_existing_dir(target),
           :ok <- check_not_private_dir(real_dir) do
        needle = String.downcase(query)
        {matches, visited, hit_limit} =
          walk_search(real_dir, real_dir, needle, show_hidden?, 0, [], 0)

        sorted =
          matches
          |> Enum.sort_by(fn e -> {if(e["is_dir"], do: 0, else: 1), String.downcase(e["rel"])} end)

        %{
          "ok" => true,
          "path" => real_dir,
          "query" => query,
          "visited" => visited,
          "truncated" => hit_limit,
          "entries" => sorted
        }
      else
        {:error, reason} when is_binary(reason) -> %{"ok" => false, "error" => reason}
        {:error, reason} -> %{"ok" => false, "error" => "搜索失败: #{inspect(reason)}"}
      end
    end
  end

  @doc false
  def preview_file(raw_path, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_preview_bytes)

    case DownloadStream.resolve_and_validate(raw_path, 50 * 1024 * 1024) do
      {:error, reason} ->
        %{"ok" => false, "error" => reason}

      {:ok, %{path: real_path, name: name, size: size}} ->
        ext = name |> Path.extname() |> String.downcase()
        mtime =
          case File.stat(real_path, time: :posix) do
            {:ok, st} -> st.mtime
            _ -> 0
          end

        cond do
          MapSet.member?(@image_exts, ext) ->
            inline_b64 =
              if size <= @max_inline_image_bytes do
                case File.read(real_path) do
                  {:ok, bytes} -> Base.encode64(bytes)
                  _ -> nil
                end
              else
                nil
              end

            %{
              "ok" => true,
              "kind" => "image",
              "path" => real_path,
              "name" => name,
              "ext" => ext,
              "size" => size,
              "mtime" => mtime,
              "mime" => guess_mime(ext),
              "base64" => inline_b64
            }

          true ->
            read_text_or_binary_preview(real_path, name, ext, size, mtime, max_bytes)
        end
    end
  end

  # --- Internal Helpers ---

  defp read_text_or_binary_preview(real_path, name, ext, size, mtime, max_bytes) do
    case File.open(real_path, [:read, :binary]) do
      {:ok, io} ->
        data =
          try do
            case IO.binread(io, max_bytes) do
              :eof -> <<>>
              {:error, _} -> :error
              bin when is_binary(bin) -> bin
            end
          after
            File.close(io)
          end

        case data do
          :error ->
            %{"ok" => false, "error" => "无法读取文件内容"}

          bin ->
            if likely_text?(bin) do
              text = sanitize_utf8(bin)

              %{
                "ok" => true,
                "kind" => "text",
                "path" => real_path,
                "name" => name,
                "ext" => ext,
                "size" => size,
                "mtime" => mtime,
                "mime" => guess_mime(ext),
                "truncated" => size > byte_size(bin),
                "content" => text
              }
            else
              %{
                "ok" => true,
                "kind" => "binary",
                "path" => real_path,
                "name" => name,
                "ext" => ext,
                "size" => size,
                "mtime" => mtime,
                "mime" => guess_mime(ext)
              }
            end
        end

      {:error, reason} ->
        %{"ok" => false, "error" => "无法打开文件: #{inspect(reason)}"}
    end
  end

  defp likely_text?(<<>>), do: true

  defp likely_text?(bin) do
    sample = binary_part(bin, 0, min(byte_size(bin), 8192))

    if :binary.match(sample, <<0>>) != :nomatch do
      false
    else
      # Count non-printable control bytes (excluding \t, \n, \r, \f, ESC)
      total = byte_size(sample)

      bad =
        sample
        |> :binary.bin_to_list()
        |> Enum.count(fn b ->
          b < 32 and b not in [9, 10, 12, 13, 27]
        end)

      bad * 100 <= total * 2
    end
  end

  defp sanitize_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      # Trim up to 3 trailing bytes in case max_bytes sliced mid-UTF-8 codepoint
      trimmed = trim_incomplete_utf8(bin, 3)

      if String.valid?(trimmed) do
        trimmed
      else
        for <<b <- bin>>, into: <<>> do
          if b < 128, do: <<b>>, else: "?"
        end
      end
    end
  end

  defp trim_incomplete_utf8(bin, 0), do: bin

  defp trim_incomplete_utf8(bin, n) when byte_size(bin) > 1 do
    sub = binary_part(bin, 0, byte_size(bin) - 1)
    if String.valid?(sub), do: sub, else: trim_incomplete_utf8(sub, n - 1)
  end

  defp trim_incomplete_utf8(bin, _), do: bin

  defp walk_search(_root, _dir, _needle, _show_hidden?, depth, acc, visited)
       when depth > @max_search_depth do
    {acc, visited, false}
  end

  defp walk_search(_root, _dir, _needle, _show_hidden?, _depth, acc, visited)
       when length(acc) >= @max_search_results or visited >= @max_search_visited do
    {acc, visited, true}
  end

  defp walk_search(root, dir, needle, show_hidden?, depth, acc, visited) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce_while(names, {acc, visited, false}, fn name, {cur_acc, cur_vis, _hit} ->
          cond do
            length(cur_acc) >= @max_search_results or cur_vis >= @max_search_visited ->
              {:halt, {cur_acc, cur_vis, true}}

            not show_hidden? and String.starts_with?(name, ".") ->
              {:cont, {cur_acc, cur_vis, false}}

            true ->
              full = Path.join(dir, name)

              if DownloadStream.private_path?(full) do
                {:cont, {cur_acc, cur_vis + 1, false}}
              else
                case File.lstat(full, time: :posix) do
                  {:ok, %{type: :directory} = stat} ->
                    next_acc =
                      if String.contains?(String.downcase(name), needle) do
                        rel = Path.relative_to(full, root)

                        [
                          %{
                            "name" => name,
                            "path" => full,
                            "rel" => rel,
                            "is_dir" => true,
                            "size" => 0,
                            "mtime" => stat.mtime,
                            "hidden" => String.starts_with?(name, "."),
                            "private" => false
                          }
                          | cur_acc
                        ]
                      else
                        cur_acc
                      end

                    if MapSet.member?(@skip_search_dirs, name) do
                      {:cont, {next_acc, cur_vis + 1, false}}
                    else
                      {sub_acc, sub_vis, sub_hit} =
                        walk_search(root, full, needle, show_hidden?, depth + 1, next_acc, cur_vis + 1)

                      if sub_hit do
                        {:halt, {sub_acc, sub_vis, true}}
                      else
                        {:cont, {sub_acc, sub_vis, false}}
                      end
                    end

                  {:ok, %{type: :regular} = stat} ->
                    next_acc =
                      if String.contains?(String.downcase(name), needle) do
                        rel = Path.relative_to(full, root)

                        [
                          %{
                            "name" => name,
                            "path" => full,
                            "rel" => rel,
                            "is_dir" => false,
                            "size" => stat.size,
                            "mtime" => stat.mtime,
                            "hidden" => String.starts_with?(name, "."),
                            "private" => false
                          }
                          | cur_acc
                        ]
                      else
                        cur_acc
                      end

                    {:cont, {next_acc, cur_vis + 1, false}}

                  _ ->
                    {:cont, {cur_acc, cur_vis + 1, false}}
                end
              end
          end
        end)

      {:error, _} ->
        {acc, visited, false}
    end
  end

  defp sort_entries(entries, "mtime") do
    Enum.sort_by(entries, fn e ->
      {if(e["is_dir"], do: 0, else: 1), -(e["mtime"] || 0), String.downcase(e["name"])}
    end)
  end

  defp sort_entries(entries, _name) do
    Enum.sort_by(entries, fn e ->
      {if(e["is_dir"], do: 0, else: 1), String.downcase(e["name"])}
    end)
  end

  defp build_shortcuts(home) do
    candidates = [
      {"主目录", home},
      {"桌面", Path.join(home, "Desktop")},
      {"下载", Path.join(home, "Downloads")},
      {"工作区", Path.join(home, "workspace")},
      {"文稿", Path.join(home, "Documents")}
    ]

    candidates
    |> Enum.filter(fn {_label, p} -> File.dir?(p) end)
    |> Enum.map(fn {label, p} -> %{"name" => label, "path" => p} end)
  end

  defp resolve_existing_dir(path) do
    if File.exists?(path) do
      real = follow_symlinks(path, 0)

      case File.stat(real) do
        {:ok, %{type: :directory}} -> {:ok, real}
        {:ok, _} -> {:error, "目标不是目录"}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :enoent}
    end
  end

  defp follow_symlinks(path, depth) when depth >= 16, do: path

  defp follow_symlinks(path, depth) do
    case File.read_link(path) do
      {:ok, target} ->
        follow_symlinks(Path.expand(target, Path.dirname(path)), depth + 1)

      {:error, _} ->
        path
    end
  end

  defp check_not_private_dir(path) do
    if DownloadStream.private_path?(path) do
      {:error, "受保护的私密目录禁止访问"}
    else
      :ok
    end
  end

  defp guess_mime(ext) do
    case ext do
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".webp" -> "image/webp"
      ".gif" -> "image/gif"
      ".pdf" -> "application/pdf"
      ".json" -> "application/json"
      ".md" -> "text/markdown"
      ".html" -> "text/html"
      ".csv" -> "text/csv"
      ".mp4" -> "video/mp4"
      ".mov" -> "video/quicktime"
      ".zip" -> "application/zip"
      _ -> "text/plain"
    end
  end

  defp reply_json_and_stop(state, map, gzip?) do
    raw = Jason.encode!(map)
    {body, compressed?} =
      if gzip? and byte_size(raw) > 256 do
        {:zlib.gzip(raw), true}
      else
        {raw, false}
      end

    header =
      Jason.encode!(%{
        "ok" => Map.get(map, "ok", false),
        "gzip" => compressed?,
        "size" => byte_size(body)
      }) <> "\n"

    send(state.owner, {:unix_data, state.stream_key, header})
    send_chunked(state, body)
    send(state.owner, {:unix_eof, state.stream_key})
    send(state.owner, {:unix_closed, state.stream_key})
    {:stop, :normal, state}
  end

  defp send_chunked(_state, <<>>), do: :ok

  defp send_chunked(state, data) when byte_size(data) <= @chunk_size do
    send(state.owner, {:unix_data, state.stream_key, data})
    :ok
  end

  defp send_chunked(state, <<chunk::binary-size(@chunk_size), rest::binary>>) do
    send(state.owner, {:unix_data, state.stream_key, chunk})
    send_chunked(state, rest)
  end
end
