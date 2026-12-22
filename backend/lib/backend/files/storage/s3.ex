defmodule Backend.Files.Storage.S3 do
  @moduledoc """
  S3-compatible object storage backend (AWS S3, Cloudflare R2, MinIO, Tigris) using SigV4
  signing over `Req`, with presigned direct-to-S3 GET and PUT URLs so file bytes bypass Phoenix.

  Configured via `FILE_STORAGE_BACKEND=s3` in `config/runtime.exs`.
  Optional `S3_PUBLIC_ENDPOINT` sets the browser-facing origin for presigned URLs while internal
  server calls (`HEAD`, `Range` GET, `CopyObject`, `DELETE`) continue using `S3_ENDPOINT`.
  When `S3_PUBLIC_ENDPOINT` is set with `S3_PATH_STYLE=false`, it is treated as a custom/CDN
  bucket domain (keys are appended directly without prepending `bucket.`).

  ## Required bucket CORS configuration

  Because browsers upload (`PUT`) and fetch (`GET`, e.g. for custom emojis, icons, and app file
  bridges) directly against S3/R2, configure CORS on the bucket to allow your web origins
  (and `capacitor://localhost` / `https://localhost` if mobile apps are used):

      [
        {
          "AllowedOrigins": ["https://your-app.example.com"],
          "AllowedMethods": ["GET", "PUT", "HEAD"],
          "AllowedHeaders": ["Content-Type", "Range"],
          "ExposeHeaders": ["ETag", "Content-Length", "Content-Range"],
          "MaxAgeSeconds": 3600
        }
      ]
  """
  @behaviour Backend.Files.Storage

  @default_get_ttl_seconds 5_400
  @default_put_ttl_seconds 900
  # AWS S3 SigV4 query-string presigned URLs allow up to 7 days (604,800 seconds).
  @max_presign_ttl_seconds 604_800
  @stream_chunk_bytes 64 * 1024

  @impl true
  def put(key, source_path) do
    with {:ok, %File.Stat{size: byte_size}} <- File.stat(source_path) do
      cfg = s3_config()

      {url, headers} =
        build_signed_request(:put, key, :unsigned_payload, cfg, DateTime.utc_now(), [
          {"content-length", Integer.to_string(byte_size)}
        ])

      stream = File.stream!(source_path, @stream_chunk_bytes, [])

      Req.request(
        method: :put,
        url: url,
        headers: headers,
        body: stream,
        decode_body: false,
        retry: :transient,
        max_retries: 2,
        retry_delay: fn attempt -> min(200 * Integer.pow(2, attempt), 2_000) end
      )
      |> case do
        {:ok, %{status: status}} when status in 200..299 -> :ok
        {:ok, %{status: status, body: body}} -> {:error, {:s3_error, status, body}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl true
  def put_binary(key, data) when is_binary(data) do
    request(:put, key, data)
    |> case do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:s3_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def fetch(key) do
    case request(:get, key, "") do
      {:ok, %{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :enoent}
      {:ok, %{status: status, body: body}} -> {:error, {:s3_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def head(key) do
    case request(:head, key, "") do
      {:ok, %{status: 200, headers: resp_headers}} ->
        byte_size =
          resp_headers
          |> header_value("content-length")
          |> parse_non_neg_int()

        etag =
          resp_headers
          |> header_value("etag")
          |> clean_etag()

        if is_integer(byte_size) do
          {:ok, %{byte_size: byte_size, etag: etag}}
        else
          {:error, :missing_content_length}
        end

      {:ok, %{status: 404}} ->
        {:error, :enoent}

      {:ok, %{status: status, body: body}} ->
        {:error, {:s3_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def fetch_range(key, offset, length)
      when is_integer(offset) and offset >= 0 and is_integer(length) and length > 0 do
    range_header = "bytes=#{offset}-#{offset + length - 1}"

    case request(:get, key, "", [{"range", range_header}]) do
      {:ok, %{status: status, body: body}} when status in [200, 206] and is_binary(body) ->
        {:ok, body}

      {:ok, %{status: 404}} ->
        {:error, :enoent}

      {:ok, %{status: 416}} ->
        {:ok, <<>>}

      {:ok, %{status: status, body: body}} ->
        {:error, {:s3_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def promote_staged(staged_key, final_key) do
    cfg = s3_config()
    clean_staged = normalize_key!(staged_key)
    encoded_source = "/#{aws_uri_encode(cfg.bucket)}/#{encode_key_path(clean_staged)}"

    case request(:put, final_key, "", [
           {"x-amz-copy-source", encoded_source},
           {"x-amz-metadata-directive", "REPLACE"}
         ]) do
      {:ok, %{status: status}} when status in 200..299 ->
        _ = delete(clean_staged)
        :ok

      {:ok, %{status: 404}} ->
        {:error, :enoent}

      {:ok, %{status: status, body: body}} ->
        {:error, {:s3_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def delete(key) do
    case request(:delete, key, "") do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:s3_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def download_source(key, opts \\ []) do
    cfg = s3_config()
    now = Keyword.get(opts, :now, DateTime.utc_now())

    ttl =
      opts
      |> Keyword.get(:expires_in, @default_get_ttl_seconds)
      |> clamp_ttl()

    response_params =
      []
      |> maybe_add_param("response-content-type", Keyword.get(opts, :content_type))
      |> maybe_add_param("response-content-disposition", Keyword.get(opts, :content_disposition))
      |> maybe_add_param("response-cache-control", Keyword.get(opts, :cache_control))

    url = presign_url(:get, key, cfg, now, ttl, query_params: response_params)
    {:presigned_url, url, DateTime.add(now, ttl, :second)}
  end

  @impl true
  def presign_put(key, opts \\ []) do
    cfg = s3_config()
    now = Keyword.get(opts, :now, DateTime.utc_now())

    ttl =
      opts
      |> Keyword.get(:expires_in, @default_put_ttl_seconds)
      |> clamp_ttl()

    byte_size = Keyword.fetch!(opts, :byte_size)
    content_type = Keyword.get(opts, :content_type, "application/octet-stream")

    signed_headers = [
      {"content-length", Integer.to_string(byte_size)},
      {"content-type", content_type}
    ]

    url = presign_url(:put, key, cfg, now, ttl, extra_signed_headers: signed_headers)

    {:ok,
     %{
       url: url,
       headers: %{"content-type" => content_type},
       expires_at: DateTime.add(now, ttl, :second)
     }}
  end

  @doc false
  def presign_url(
        method,
        key,
        cfg,
        now \\ DateTime.utc_now(),
        expires_in \\ @default_get_ttl_seconds,
        opts \\ []
      ) do
    clean_key = normalize_key!(key)
    {base_url, host, canonical_uri} = public_object_url(cfg, clean_key)

    amz_date = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    date_stamp = Calendar.strftime(now, "%Y%m%d")
    region = cfg.region
    credential_scope = "#{date_stamp}/#{region}/s3/aws4_request"

    extra_signed_headers =
      opts
      |> Keyword.get(:extra_signed_headers, [])
      |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), String.trim(to_string(v))} end)

    signable_headers =
      ([{"host", host}] ++ extra_signed_headers)
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.sort_by(&elem(&1, 0))

    canonical_headers =
      Enum.map_join(signable_headers, "", fn {k, v} -> "#{k}:#{v}\n" end)

    signed_headers = Enum.map_join(signable_headers, ";", &elem(&1, 0))

    session_token = Map.get(cfg, :session_token)
    extra_query = Keyword.get(opts, :query_params, [])

    base_query_params =
      [
        {"X-Amz-Algorithm", "AWS4-HMAC-SHA256"},
        {"X-Amz-Credential", "#{cfg.access_key_id}/#{credential_scope}"},
        {"X-Amz-Date", amz_date},
        {"X-Amz-Expires", Integer.to_string(clamp_ttl(expires_in))},
        {"X-Amz-SignedHeaders", signed_headers}
      ] ++
        if(is_binary(session_token) and session_token != "",
          do: [{"X-Amz-Security-Token", session_token}],
          else: []
        ) ++ extra_query

    canonical_query = encode_canonical_query(base_query_params)

    canonical_request =
      Enum.join(
        [
          method |> Atom.to_string() |> String.upcase(),
          canonical_uri,
          canonical_query,
          canonical_headers,
          signed_headers,
          "UNSIGNED-PAYLOAD"
        ],
        "\n"
      )

    string_to_sign =
      Enum.join(
        [
          "AWS4-HMAC-SHA256",
          amz_date,
          credential_scope,
          sha256_hex(canonical_request)
        ],
        "\n"
      )

    signature =
      signing_key(cfg.secret_access_key, date_stamp, region)
      |> hmac_sha256(string_to_sign)
      |> Base.encode16(case: :lower)

    "#{base_url}?#{canonical_query}&X-Amz-Signature=#{signature}"
  end

  @doc false
  def build_signed_request(method, key, body, cfg, now \\ DateTime.utc_now(), extra_headers \\ []) do
    clean_key = normalize_key!(key)
    {url, host, canonical_uri} = object_url(cfg, clean_key)

    amz_date = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    date_stamp = Calendar.strftime(now, "%Y%m%d")

    payload_hash =
      case body do
        :unsigned_payload -> "UNSIGNED-PAYLOAD"
        bin when is_binary(bin) -> sha256_hex(bin)
      end

    region = cfg.region
    session_token = Map.get(cfg, :session_token)

    normalized_extra =
      Enum.map(extra_headers, fn {k, v} ->
        {String.downcase(to_string(k)), String.trim(to_string(v))}
      end)

    signable_headers =
      ([
         {"host", host},
         {"x-amz-content-sha256", payload_hash},
         {"x-amz-date", amz_date}
       ] ++
         if(is_binary(session_token) and session_token != "",
           do: [{"x-amz-security-token", session_token}],
           else: []
         ) ++ normalized_extra)
      |> Enum.uniq_by(&elem(&1, 0))

    sorted_headers = Enum.sort_by(signable_headers, &elem(&1, 0))

    canonical_headers =
      Enum.map_join(sorted_headers, "", fn {k, v} -> "#{k}:#{String.trim(v)}\n" end)

    signed_headers = Enum.map_join(sorted_headers, ";", &elem(&1, 0))

    canonical_request =
      Enum.join(
        [
          method |> Atom.to_string() |> String.upcase(),
          canonical_uri,
          "",
          canonical_headers,
          signed_headers,
          payload_hash
        ],
        "\n"
      )

    credential_scope = "#{date_stamp}/#{region}/s3/aws4_request"

    string_to_sign =
      Enum.join(
        [
          "AWS4-HMAC-SHA256",
          amz_date,
          credential_scope,
          sha256_hex(canonical_request)
        ],
        "\n"
      )

    signature =
      signing_key(cfg.secret_access_key, date_stamp, region)
      |> hmac_sha256(string_to_sign)
      |> Base.encode16(case: :lower)

    authorization =
      "AWS4-HMAC-SHA256 Credential=#{cfg.access_key_id}/#{credential_scope}, SignedHeaders=#{signed_headers}, Signature=#{signature}"

    headers = sorted_headers ++ [{"authorization", authorization}]

    {url, headers}
  end

  defp request(method, key, body, extra_headers \\ []) do
    cfg = s3_config()
    {url, headers} = build_signed_request(method, key, body, cfg, DateTime.utc_now(), extra_headers)

    opts =
      [
        method: method,
        url: url,
        headers: headers,
        decode_body: false,
        retry: :transient,
        max_retries: 3,
        retry_delay: fn attempt -> min(200 * Integer.pow(2, attempt), 2_000) end
      ] ++ if(method == :put, do: [body: body], else: [])

    Req.request(opts)
  end

  defp encode_canonical_query(params) do
    params
    |> Enum.map(fn {k, v} -> {aws_uri_encode(to_string(k)), aws_uri_encode(to_string(v))} end)
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> "#{k}=#{v}" end)
  end

  defp encode_key_path(clean_key) do
    clean_key
    |> String.split("/")
    |> Enum.map_join("/", &aws_uri_encode/1)
  end

  defp aws_uri_encode(str) do
    URI.encode(str, &URI.char_unreserved?/1)
  end

  # When `public_endpoint` is explicitly configured with `path_style: false`, treat it as a
  # custom/CDN bucket domain (do not prepend `bucket.` onto the custom host).
  defp public_object_url(%{public_endpoint: ep, path_style: false}, clean_key)
       when is_binary(ep) and ep != "" do
    encoded_key = encode_key_path(clean_key)
    {scheme, host} = parse_scheme_host(ep)
    canonical_uri = "/#{encoded_key}"
    {"#{scheme}://#{host}#{canonical_uri}", host, canonical_uri}
  end

  defp public_object_url(%{public_endpoint: ep} = cfg, clean_key)
       when is_binary(ep) and ep != "" do
    object_url(%{cfg | endpoint: ep}, clean_key)
  end

  defp public_object_url(cfg, clean_key), do: object_url(cfg, clean_key)

  defp object_url(cfg, clean_key) do
    encoded_key = encode_key_path(clean_key)
    {scheme, host} = parse_scheme_host(cfg.endpoint)

    if cfg.path_style do
      canonical_uri = "/#{cfg.bucket}/#{encoded_key}"
      {"#{scheme}://#{host}#{canonical_uri}", host, canonical_uri}
    else
      v_host = "#{cfg.bucket}.#{host}"
      canonical_uri = "/#{encoded_key}"
      {"#{scheme}://#{v_host}#{canonical_uri}", v_host, canonical_uri}
    end
  end

  defp parse_scheme_host(endpoint) do
    uri = URI.parse(endpoint)
    scheme = uri.scheme || "https"

    default_port? =
      (scheme == "https" and uri.port in [nil, 443]) or
        (scheme == "http" and uri.port in [nil, 80])

    host = if default_port?, do: uri.host, else: "#{uri.host}:#{uri.port}"
    {scheme, host}
  end

  defp normalize_key!(key) when is_binary(key) do
    parts = key |> String.trim_leading("/") |> String.split("/", trim: true)

    if parts == [] or Enum.any?(parts, &(&1 in [".", ".."])) do
      raise ArgumentError, "invalid storage key"
    end

    Enum.join(parts, "/")
  end

  @doc false
  def s3_config(opts \\ Application.fetch_env!(:backend, Backend.Files.Storage)) do
    region = Keyword.get(opts, :region, "auto")
    bucket = Keyword.fetch!(opts, :bucket)

    endpoint =
      case Keyword.get(opts, :endpoint) do
        ep when is_binary(ep) and ep != "" ->
          ep

        _ when region == "auto" ->
          raise ArgumentError,
                "S3_ENDPOINT is required when S3_REGION is \"auto\" (or set an AWS region such as us-east-1)"

        _ ->
          "https://s3.#{region}.amazonaws.com"
      end

    public_endpoint =
      case Keyword.get(opts, :public_endpoint) do
        ep when is_binary(ep) and ep != "" -> String.trim_trailing(ep, "/")
        _ -> nil
      end

    %{
      bucket: bucket,
      region: region,
      endpoint: String.trim_trailing(endpoint, "/"),
      public_endpoint: public_endpoint,
      access_key_id: Keyword.fetch!(opts, :access_key_id),
      secret_access_key: Keyword.fetch!(opts, :secret_access_key),
      session_token: Keyword.get(opts, :session_token),
      path_style: Keyword.get(opts, :path_style, true)
    }
  end

  defp signing_key(secret_access_key, date_stamp, region) do
    "AWS4#{secret_access_key}"
    |> hmac_sha256(date_stamp)
    |> hmac_sha256(region)
    |> hmac_sha256("s3")
    |> hmac_sha256("aws4_request")
  end

  defp clamp_ttl(ttl) when is_integer(ttl), do: ttl |> max(1) |> min(@max_presign_ttl_seconds)
  defp clamp_ttl(_), do: @default_get_ttl_seconds

  defp maybe_add_param(list, _key, nil), do: list
  defp maybe_add_param(list, _key, ""), do: list
  defp maybe_add_param(list, key, value), do: list ++ [{key, to_string(value)}]

  defp header_value(headers, name) when is_map(headers) do
    case Map.get(headers, name) do
      [value | _] -> value
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp header_value(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == name, do: v
    end)
  end

  defp header_value(_, _), do: nil

  defp parse_non_neg_int(str) when is_binary(str) do
    case Integer.parse(String.trim(str)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_int(_), do: nil

  defp clean_etag(etag) when is_binary(etag) do
    etag
    |> String.trim()
    |> String.trim("\"")
    |> case do
      "" -> nil
      value -> value
    end
  end

  defp clean_etag(_), do: nil

  defp sha256_hex(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  defp hmac_sha256(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
end
