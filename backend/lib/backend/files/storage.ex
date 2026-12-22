defmodule Backend.Files.Storage do
  @callback put(String.t(), Path.t()) :: :ok | {:error, term()}
  @callback put_binary(String.t(), binary()) :: :ok | {:error, term()}
  @callback fetch(String.t()) :: {:ok, binary()} | {:error, term()}
  @callback head(String.t()) ::
              {:ok, %{byte_size: non_neg_integer(), etag: String.t() | nil}} | {:error, term()}
  @callback fetch_range(String.t(), non_neg_integer(), non_neg_integer()) ::
              {:ok, binary()} | {:error, term()}
  @callback promote_staged(String.t(), String.t()) :: :ok | {:error, term()}
  @callback delete(String.t()) :: :ok | {:error, term()}
  @callback download_source(String.t(), keyword()) ::
              {:local_path, Path.t()}
              | {:presigned_url, String.t(), DateTime.t()}
              | {:error, term()}
  @callback presign_put(String.t(), keyword()) ::
              {:ok, %{url: String.t(), headers: map(), expires_at: DateTime.t()}}
              | :unsupported
              | {:error, term()}

  def backend, do: config() |> Keyword.fetch!(:backend)
  def put(key, source_path), do: backend().put(key, source_path)
  def put_binary(key, data) when is_binary(data), do: backend().put_binary(key, data)
  def fetch(key), do: backend().fetch(key)
  def head(key), do: backend().head(key)
  def fetch_range(key, offset, length), do: backend().fetch_range(key, offset, length)
  def promote_staged(staged_key, final_key), do: backend().promote_staged(staged_key, final_key)
  def delete(key), do: backend().delete(key)
  def download_source(key, opts \\ []), do: backend().download_source(key, opts)
  def presign_put(key, opts \\ []), do: backend().presign_put(key, opts)
  def max_upload_bytes, do: config() |> Keyword.fetch!(:max_upload_bytes)
  def max_workspace_bytes, do: config() |> Keyword.get(:max_workspace_bytes, 5 * 1024 * 1024 * 1024)
  def max_app_bytes, do: config() |> Keyword.get(:max_app_bytes, 500 * 1024 * 1024)

  def sweep_stale_temps(max_age_seconds \\ 3_600) do
    mod = backend()

    if function_exported?(mod, :sweep_stale_temps, 1) do
      mod.sweep_stale_temps(max_age_seconds)
    else
      0
    end
  end

  def backend_name do
    backend() |> Module.split() |> List.last() |> String.downcase()
  end

  defp config, do: Application.fetch_env!(:backend, __MODULE__)
end
