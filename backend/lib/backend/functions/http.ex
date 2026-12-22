defmodule Backend.Functions.Http do
  @moduledoc """
  SSRF-safe outbound HTTP fetcher for app actions (`Backend.Functions`).

  Enforces the app's configured `network_mode` (`"off"` | `"allowlist"` | `"unrestricted"`) and
  `allowed_origins`, rejects non-HTTP(S) schemes and credentials in URLs, resolves DNS and blocks
  all private / loopback / link-local / CGNAT / multicast / reserved IPv4 and IPv6 addresses,
  re-validates every redirect hop, and enforces strict timeout and response size limits.
  """

  alias Backend.Apps.App

  @allowed_methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  @default_timeout_ms 10_000
  @max_timeout_ms 15_000
  @default_max_bytes 5 * 1024 * 1024
  @max_bytes_limit 5 * 1024 * 1024
  @max_redirects 5
  @max_request_body_bytes 2 * 1024 * 1024

  @blocked_request_headers MapSet.new([
                             "host",
                             "content-length",
                             "connection",
                             "transfer-encoding",
                             "keep-alive",
                             "proxy-authorization",
                             "proxy-connection",
                             "te",
                             "trailer",
                             "upgrade"
                           ])

  @doc """
  Executes an outbound HTTP request on behalf of an app action.

  Returns `{:ok, %{status, statusText, ok, url, redirected, headers, bodyBase64}}` or
  `{:error, message}`.
  """
  def fetch(%App{} = app, request) when is_map(request) do
    with {:ok, raw_url} <- require_url(request["url"]),
         {:ok, method} <- parse_method(request["method"]),
         {:ok, headers} <- sanitize_headers(request["headers"]),
         {:ok, body} <- parse_body(request),
         timeout_ms <- clamp_timeout(request["timeoutMs"]),
         max_bytes <- clamp_max_bytes(request["maxBytes"]) do
      do_fetch(app, raw_url, method, headers, body, timeout_ms, max_bytes, 0, false)
    end
  end

  def fetch(_, _), do: {:error, "fetch requires a request object with a url"}

  @doc """
  Checks whether `uri` is permitted by `app.network_mode` and `app.allowed_origins`.
  """
  def check_policy(%App{network_mode: "off"}, _uri) do
    {:error, "Outbound network access is disabled for this app (enable it in Manage -> Access)"}
  end

  def check_policy(%App{network_mode: "unrestricted"}, %URI{} = uri) do
    with {:ok, _origin} <- canonical_origin(uri), do: :ok
  end

  def check_policy(%App{network_mode: "allowlist", allowed_origins: origins}, %URI{} = uri) do
    with {:ok, origin} <- canonical_origin(uri) do
      if Enum.any?(origins || [], &origin_matches?(&1, uri, origin)) do
        :ok
      else
        {:error, "Origin #{origin} is not in this app's allowed origins"}
      end
    end
  end

  def check_policy(_app, _uri) do
    {:error, "Outbound network access is disabled for this app"}
  end

  @doc """
  Validates a URI for SSRF safety and returns `{:ok, uri, resolved_ips}` where every resolved IP
  is a globally routable public address.
  """
  def validate_and_resolve(url) when is_binary(url) do
    uri = URI.parse(String.trim(url))

    with {:ok, _origin} <- canonical_origin(uri),
         {:ok, ips} <- resolve_public_ips(uri.host) do
      {:ok, uri, ips}
    end
  end

  @doc """
  Returns true if `ip` (an Erlang IPv4 4-tuple or IPv6 8-tuple) is a publicly routable unicast
  address; returns false for loopback, RFC1918 private, CGNAT, link-local, cloud metadata,
  IPv6 ULA, multicast, unspecified, and documentation/reserved ranges.
  """
  def public_ip?({a, b, c, d})
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 do
    cond do
      # 0.0.0.0/8 (unspecified / "this network")
      a == 0 -> false
      # 10.0.0.0/8 (RFC 1918 private)
      a == 10 -> false
      # 100.64.0.0/10 (RFC 6598 carrier-grade NAT / shared address space)
      a == 100 and b in 64..127 -> false
      # 127.0.0.0/8 (loopback)
      a == 127 -> false
      # 169.254.0.0/16 (link-local & cloud metadata 169.254.169.254)
      a == 169 and b == 254 -> false
      # 172.16.0.0/12 (RFC 1918 private)
      a == 172 and b in 16..31 -> false
      # 192.0.0.0/24 (IETF protocol assignments)
      a == 192 and b == 0 and c == 0 -> false
      # 192.0.2.0/24 (TEST-NET-1)
      a == 192 and b == 0 and c == 2 -> false
      # 192.168.0.0/16 (RFC 1918 private)
      a == 192 and b == 168 -> false
      # 198.18.0.0/15 (benchmarking)
      a == 198 and b in 18..19 -> false
      # 198.51.100.0/24 (TEST-NET-2)
      a == 198 and b == 51 and c == 100 -> false
      # 203.0.113.0/24 (TEST-NET-3)
      a == 203 and b == 0 and c == 113 -> false
      # 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved / broadcast)
      a >= 224 -> false
      true -> true
    end
  end

  def public_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  def public_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: false

  # IPv4-mapped IPv6 (::ffff:a.b.c.d)
  def public_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    public_ip?({Bitwise.bsr(hi, 8), Bitwise.band(hi, 0xFF), Bitwise.bsr(lo, 8), Bitwise.band(lo, 0xFF)})
  end

  # IPv4-compatible / NAT64 (64:ff9b::/96)
  def public_ip?({0x0064, 0xFF9B, _, _, _, _, hi, lo}) do
    public_ip?({Bitwise.bsr(hi, 8), Bitwise.band(hi, 0xFF), Bitwise.bsr(lo, 8), Bitwise.band(lo, 0xFF)})
  end

  def public_ip?({a, b, _, _, _, _, _, _})
      when a in 0..65535 and b in 0..65535 do
    cond do
      # Discard prefix 100::/64
      a == 0x0100 -> false
      # Documentation 2001:db8::/32
      a == 0x2001 and b == 0x0DB8 -> false
      # Unique local fc00::/7
      Bitwise.band(a, 0xFE00) == 0xFC00 -> false
      # Link-local fe80::/10
      Bitwise.band(a, 0xFFC0) == 0xFE80 -> false
      # Site-local (deprecated) fec0::/10
      Bitwise.band(a, 0xFFC0) == 0xFEC0 -> false
      # Multicast ff00::/8
      Bitwise.band(a, 0xFF00) == 0xFF00 -> false
      true -> true
    end
  end

  def public_ip?(_), do: false

  ## Internals

  defp do_fetch(app, url, method, headers, body, timeout_ms, max_bytes, hops, redirected?) do
    with {:ok, uri, [pinned_ip | _]} <- validate_and_resolve(url),
         :ok <- check_policy(app, uri) do
      case perform_request(uri, pinned_ip, method, headers, body, timeout_ms, max_bytes) do
        {:ok, %{status: status, headers: resp_headers} = resp}
        when status in [301, 302, 303, 307, 308] ->
          if hops >= @max_redirects do
            {:error, "Too many redirects (maximum #{@max_redirects})"}
          else
            case find_header(resp_headers, "location") do
              nil ->
                {:ok, format_response(resp, URI.to_string(uri), redirected?)}

              location ->
                next_uri = URI.merge(uri, location)
                next_url = URI.to_string(next_uri)

                {next_method, next_body} =
                  if status == 303 or (status in [301, 302] and method == "POST") do
                    {"GET", nil}
                  else
                    {method, body}
                  end

                next_headers =
                  if same_origin?(uri, next_uri) do
                    headers
                  else
                    Enum.reject(headers, fn {k, _} ->
                      String.downcase(k) in ["authorization", "cookie"]
                    end)
                  end

                do_fetch(
                  app,
                  next_url,
                  next_method,
                  next_headers,
                  next_body,
                  timeout_ms,
                  max_bytes,
                  hops + 1,
                  true
                )
            end
          end

        {:ok, resp} ->
          {:ok, format_response(resp, URI.to_string(uri), redirected?)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp perform_request(uri, pinned_ip, method, headers, body, timeout_ms, max_bytes) do
    case Application.get_env(:backend, :action_http_adapter) do
      adapter when is_function(adapter, 1) ->
        adapter.(%{
          url: URI.to_string(uri),
          hostname: uri.host,
          pinned_ip: pinned_ip,
          method: method,
          headers: headers,
          body: body,
          timeout_ms: timeout_ms,
          max_bytes: max_bytes
        })

      _ ->
        perform_req(uri, pinned_ip, method, headers, body, timeout_ms, max_bytes)
    end
  end

  defp perform_req(%URI{} = uri, pinned_ip, method, headers, body, timeout_ms, max_bytes) do
    req_method = method |> String.downcase() |> String.to_existing_atom()

    req_headers =
      if Enum.any?(headers, fn {k, _} -> String.downcase(k) == "user-agent" end) do
        headers
      else
        [{"user-agent", "draftet-app/1.0"} | headers]
      end

    # Pin the TCP connection directly to the validated IP (preventing DNS rebinding),
    # while preserving the HTTP Host header and TLS SNI / certificate hostname check.
    pinned_uri = %URI{uri | host: format_ip_for_uri(pinned_ip)}
    req_headers = [{"host", format_host_header(uri)} | req_headers]

    connect_opts =
      [hostname: uri.host, timeout: min(timeout_ms, 5_000)] ++
        if tuple_size(pinned_ip) == 8, do: [transport_opts: [inet6: true]], else: []

    into_fun = fn {:data, chunk}, {req, resp} ->
      acc = Req.Response.get_private(resp, :body_acc, [])
      size = Req.Response.get_private(resp, :body_size, 0) + byte_size(chunk)

      if size > max_bytes do
        {:halt, {req, Req.Response.put_private(resp, :too_large, true)}}
      else
        resp =
          resp
          |> Req.Response.put_private(:body_acc, [chunk | acc])
          |> Req.Response.put_private(:body_size, size)

        {:cont, {req, resp}}
      end
    end

    opts = [
      method: req_method,
      url: URI.to_string(pinned_uri),
      headers: req_headers,
      body: body,
      redirect: false,
      retry: false,
      decode_body: false,
      compressed: true,
      receive_timeout: timeout_ms,
      connect_options: connect_opts,
      into: into_fun
    ]

    case Req.request(opts) do
      {:ok, %Req.Response{} = resp} ->
        if Req.Response.get_private(resp, :too_large, false) do
          {:error, "Response body exceeded limit of #{max_bytes} bytes"}
        else
          raw_body =
            resp
            |> Req.Response.get_private(:body_acc, [])
            |> Enum.reverse()
            |> IO.iodata_to_binary()

          flat_headers =
            for {name, values} <- resp.headers,
                value <- List.wrap(values),
                do: {String.downcase(to_string(name)), to_string(value)}

          {:ok, %{status: resp.status, headers: flat_headers, body: raw_body}}
        end

      {:error, exception} ->
        {:error, "HTTP request failed: #{Exception.message(exception)}"}
    end
  end

  defp format_ip_for_uri(ip) when tuple_size(ip) == 4, do: ip |> :inet.ntoa() |> to_string()
  defp format_ip_for_uri(ip) when tuple_size(ip) == 8, do: "[#{:inet.ntoa(ip)}]"

  defp format_host_header(%URI{scheme: scheme, host: host, port: port}) do
    default_port = if String.downcase(scheme || "") == "https", do: 443, else: 80
    if is_integer(port) and port != default_port, do: "#{host}:#{port}", else: host
  end

  defp format_response(%{status: status, headers: headers, body: body}, final_url, redirected?) do
    header_pairs =
      Enum.map(headers, fn {k, v} -> [String.downcase(to_string(k)), to_string(v)] end)

    %{
      status: status,
      statusText: status_text(status),
      ok: status >= 200 and status < 300,
      url: final_url,
      redirected: redirected?,
      headers: header_pairs,
      bodyBase64: Base.encode64(body || <<>>)
    }
  end

  defp status_text(status) do
    Plug.Conn.Status.reason_phrase(status)
  rescue
    _ -> ""
  end

  defp resolve_public_ips(host) when is_binary(host) do
    case Application.get_env(:backend, :action_http_resolver) do
      resolver when is_function(resolver, 1) ->
        check_resolved_ips(host, resolver.(host))

      _ ->
        charlist = String.to_charlist(host)

        case :inet.parse_address(charlist) do
          {:ok, ip} ->
            check_resolved_ips(host, [ip])

          {:error, _} ->
            v4 =
              case :inet.getaddrs(charlist, :inet) do
                {:ok, addrs} -> addrs
                _ -> []
              end

            v6 =
              case :inet.getaddrs(charlist, :inet6) do
                {:ok, addrs} -> addrs
                _ -> []
              end

            check_resolved_ips(host, v4 ++ v6)
        end
    end
  end

  defp check_resolved_ips(host, []),
    do: {:error, "Could not resolve host #{host}"}

  defp check_resolved_ips(host, ips) when is_list(ips) do
    if Enum.all?(ips, &public_ip?/1) do
      {:ok, ips}
    else
      {:error, "Blocked request to private or non-public address for host #{host}"}
    end
  end

  defp canonical_origin(%URI{} = uri) do
    scheme = uri.scheme && String.downcase(uri.scheme)

    cond do
      scheme not in ["http", "https"] ->
        {:error, "Only http:// and https:// URLs are allowed"}

      not is_binary(uri.host) or uri.host == "" ->
        {:error, "URL must include a hostname"}

      not is_nil(uri.userinfo) ->
        {:error, "URL must not include credentials"}

      true ->
        host = String.downcase(uri.host)
        default_port = if scheme == "https", do: 443, else: 80
        port = uri.port || default_port
        port_suffix = if port != default_port, do: ":#{port}", else: ""
        {:ok, "#{scheme}://#{host}#{port_suffix}"}
    end
  end

  defp origin_matches?(pattern, %URI{} = uri, canonical) when is_binary(pattern) do
    cond do
      pattern == canonical ->
        true

      String.contains?(pattern, "://*.") ->
        [p_scheme, p_rest] = String.split(pattern, "://", parts: 2)
        u_scheme = String.downcase(uri.scheme || "")
        default_port = if u_scheme == "https", do: 443, else: 80
        u_port = uri.port || default_port
        u_host = String.downcase(uri.host || "")

        {p_host, p_port} =
          case String.split(p_rest, ":", parts: 2) do
            [h] -> {h, if(p_scheme == "https", do: 443, else: 80)}
            [h, port_str] -> {h, String.to_integer(port_str)}
          end

        "*." <> suffix = p_host

        u_scheme == p_scheme and u_port == p_port and
          String.ends_with?(u_host, "." <> suffix) and
          byte_size(u_host) > byte_size(suffix) + 1

      true ->
        false
    end
  end

  defp origin_matches?(_, _, _), do: false

  defp same_origin?(%URI{} = a, %URI{} = b) do
    with {:ok, oa} <- canonical_origin(a),
         {:ok, ob} <- canonical_origin(b) do
      oa == ob
    else
      _ -> false
    end
  end

  defp find_header(headers, name) do
    down = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == down, do: to_string(v)
    end)
  end

  defp require_url(url) when is_binary(url) and byte_size(url) > 0 and byte_size(url) <= 4096,
    do: {:ok, url}

  defp require_url(_), do: {:error, "fetch requires a non-empty url string"}

  defp parse_method(nil), do: {:ok, "GET"}

  defp parse_method(method) when is_binary(method) do
    upper = method |> String.trim() |> String.upcase()

    if upper in @allowed_methods do
      {:ok, upper}
    else
      {:error, "Unsupported HTTP method #{inspect(method)}"}
    end
  end

  defp parse_method(_), do: {:error, "HTTP method must be a string"}

  defp sanitize_headers(nil), do: {:ok, []}

  defp sanitize_headers(headers) when is_map(headers) do
    headers
    |> Enum.reduce_while({:ok, []}, fn {k, v}, {:ok, acc} ->
      key = to_string(k) |> String.trim()
      lower = String.downcase(key)

      cond do
        key == "" or String.contains?(key, ["\r", "\n"]) ->
          {:halt, {:error, "Invalid HTTP header name"}}

        MapSet.member?(@blocked_request_headers, lower) ->
          {:cont, {:ok, acc}}

        is_binary(v) or is_number(v) or is_boolean(v) ->
          val = to_string(v)

          if String.contains?(val, ["\r", "\n"]) do
            {:halt, {:error, "Invalid HTTP header value for #{key}"}}
          else
            {:cont, {:ok, [{key, val} | acc]}}
          end

        true ->
          {:halt, {:error, "Invalid HTTP header value for #{key}"}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp sanitize_headers(headers) when is_list(headers) do
    pairs =
      Enum.reduce_while(headers, {:ok, %{}}, fn
        [k, v], {:ok, acc} when is_binary(k) -> {:cont, {:ok, Map.put(acc, k, v)}}
        _, _ -> {:halt, {:error, "headers must be an object or list of [name, value] pairs"}}
      end)

    with {:ok, map} <- pairs, do: sanitize_headers(map)
  end

  defp sanitize_headers(_), do: {:error, "headers must be an object"}

  defp parse_body(%{"bodyBase64" => b64}) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bytes} when byte_size(bytes) <= @max_request_body_bytes -> {:ok, bytes}
      {:ok, _} -> {:error, "Request body exceeds #{@max_request_body_bytes} bytes"}
      :error -> {:error, "Invalid base64 request body"}
    end
  end

  defp parse_body(%{"body" => body}) when is_binary(body) do
    if byte_size(body) <= @max_request_body_bytes do
      {:ok, body}
    else
      {:error, "Request body exceeds #{@max_request_body_bytes} bytes"}
    end
  end

  defp parse_body(_), do: {:ok, nil}

  defp clamp_timeout(ms) when is_integer(ms) and ms > 0, do: min(ms, @max_timeout_ms)
  defp clamp_timeout(ms) when is_float(ms) and ms > 0, do: min(trunc(ms), @max_timeout_ms)
  defp clamp_timeout(_), do: @default_timeout_ms

  defp clamp_max_bytes(n) when is_integer(n) and n > 0, do: min(n, @max_bytes_limit)
  defp clamp_max_bytes(_), do: @default_max_bytes
end
