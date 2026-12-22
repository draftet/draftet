defmodule Backend.Files.Storage.Local do
  @behaviour Backend.Files.Storage

  @impl true
  def put(key, source_path) do
    path = path_for!(key)
    dir = Path.dirname(path)
    tmp = Path.join(dir, ".tmp-#{System.unique_integer([:positive, :monotonic])}")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.cp(source_path, tmp),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        File.rm(tmp)
        error
    end
  end

  @impl true
  def put_binary(key, data) when is_binary(data) do
    path = path_for!(key)
    dir = Path.dirname(path)
    tmp = Path.join(dir, ".tmp-#{System.unique_integer([:positive, :monotonic])}")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, data),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        File.rm(tmp)
        error
    end
  end

  @impl true
  def fetch(key), do: key |> path_for!() |> File.read()

  @impl true
  def head(key) do
    path = path_for!(key)

    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, %{byte_size: size, etag: nil}}
      {:ok, _other} -> {:error, :enoent}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def fetch_range(key, offset, length)
      when is_integer(offset) and offset >= 0 and is_integer(length) and length > 0 do
    path = path_for!(key)

    case File.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        try do
          case :file.pread(fd, offset, length) do
            {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
            :eof -> {:ok, <<>>}
            {:error, reason} -> {:error, reason}
          end
        after
          File.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def promote_staged(staged_key, final_key) do
    staged_path = path_for!(staged_key)
    final_path = path_for!(final_key)

    with :ok <- File.mkdir_p(Path.dirname(final_path)),
         :ok <- File.rename(staged_path, final_path) do
      :ok
    end
  end

  @impl true
  def delete(key) do
    case key |> path_for!() |> File.rm() do
      :ok -> :ok
      {:error, :enoent} -> :ok
      error -> error
    end
  end

  @impl true
  def download_source(key, _opts \\ []) do
    path = path_for!(key)

    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> {:local_path, path}
      {:ok, _other} -> {:error, :enoent}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def presign_put(_key, _opts \\ []), do: :unsupported

  @doc """
  Prepares a temporary file in the destination directory for streaming a direct local PUT upload
  without buffering in RAM, then commits it atomically into `key` once complete.
  """
  def open_staged_write(key) do
    path = path_for!(key)
    dir = Path.dirname(path)
    tmp = Path.join(dir, ".upload-#{System.unique_integer([:positive, :monotonic])}")

    with :ok <- File.mkdir_p(dir),
         {:ok, fd} <- File.open(tmp, [:write, :binary, :raw]) do
      {:ok, tmp, fd}
    end
  end

  def commit_staged_write(tmp_path, key) do
    path = path_for!(key)

    case File.rename(tmp_path, path) do
      :ok ->
        :ok

      error ->
        File.rm(tmp_path)
        error
    end
  end

  @doc """
  Sweeps orphaned `.upload-*` and `.tmp-*` temporary files older than `max_age_seconds`
  from the local storage directory (e.g. after a hard process kill or crash).
  """
  def sweep_stale_temps(max_age_seconds \\ 3_600) do
    root = storage_root()
    cutoff = System.os_time(:second) - max_age_seconds

    if File.dir?(root) do
      sweep_dir(root, cutoff, 0)
    else
      0
    end
  end

  defp sweep_dir(dir, cutoff, acc) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, acc, fn entry, count ->
          full = Path.join(dir, entry)

          cond do
            String.starts_with?(entry, ".upload-") or String.starts_with?(entry, ".tmp-") ->
              maybe_remove_stale_temp(full, cutoff, count)

            File.dir?(full) ->
              sweep_dir(full, cutoff, count)

            true ->
              count
          end
        end)

      {:error, _} ->
        acc
    end
  end

  defp maybe_remove_stale_temp(path, cutoff, count) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime <= cutoff ->
        case File.rm(path) do
          :ok -> count + 1
          _ -> count
        end

      _ ->
        count
    end
  end

  defp path_for!(key) do
    root = storage_root()
    path = Path.expand(key, root)
    relative = Path.relative_to(path, root)

    unless Path.type(relative) == :relative and List.first(Path.split(relative)) != ".." do
      raise ArgumentError, "invalid storage key"
    end

    path
  end

  defp storage_root do
    :backend
    |> Application.fetch_env!(Backend.Files.Storage)
    |> Keyword.fetch!(:root)
    |> Path.expand()
  end
end
