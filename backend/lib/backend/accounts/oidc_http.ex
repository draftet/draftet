defmodule Backend.Accounts.OidcHttp do
  @moduledoc """
  SSRF-safe HTTP adapter for outbound OpenID Connect requests (discovery, JWKS, token exchange,
  userinfo, and end-session discovery).

  Enforces HTTPS (with an opt-in localhost HTTP allowance for local dev/test), blocks private,
  loopback, link-local, and cloud-metadata IP ranges unless `oidc_allow_private_ips` is enabled,
  and disables HTTP redirects so validated URLs cannot redirect to internal hosts.
  """

  import Bitwise

  alias Assent.{HTTPAdapter, HTTPAdapter.HTTPResponse}

  @behaviour HTTPAdapter

  @localhost_hosts ~w(localhost 127.0.0.1 [::1] ::1)

  @impl HTTPAdapter
  def request(method, url, body, headers, req_opts \\ nil) do
    with :ok <- validate_url(url, allow_query: true, resolve_dns: true) do
      req_headers = headers ++ [HTTPAdapter.user_agent_header()]

      opts =
        [
          method: method,
          url: url,
          headers: req_headers,
          body: body,
          redirect: false,
          retry: false,
          receive_timeout: 5_000,
          connect_options: [timeout: 5_000]
        ]
        |> Keyword.merge(req_opts || [])

      opts
      |> Req.new()
      |> Req.request()
      |> case do
        {:ok, response} ->
          resp_headers =
            Enum.flat_map(response.headers, fn
              {key, values} when is_list(values) ->
                Enum.map(values, &{String.downcase(to_string(key)), to_string(&1)})

              {key, value} ->
                [{String.downcase(to_string(key)), to_string(value)}]
            end)

          {:ok, %HTTPResponse{status: response.status, headers: resp_headers, body: response.body}}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  def get_json(url, opts \\ []) do
    with :ok <- validate_url(url, allow_query: true, resolve_dns: true) do
      req_opts =
        [
          url: url,
          redirect: false,
          retry: false,
          receive_timeout: 3_000,
          connect_options: [timeout: 3_000]
        ]
        |> Keyword.merge(opts)

      case Req.get(req_opts) do
        {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
        {:ok, %{status: status}} -> {:error, {:http_status, status}}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    error -> {:error, error}
  end

  def validate_url(url, opts \\ [])

  def validate_url(url, opts) when is_binary(url) do
    allow_query? = Keyword.get(opts, :allow_query, false)
    resolve_dns? = Keyword.get(opts, :resolve_dns, false)
    allow_localhost_http? = Application.get_env(:backend, :oidc_allow_localhost_http, false)
    allow_private_ips? = Application.get_env(:backend, :oidc_allow_private_ips, false)

    case URI.parse(url) do
      %URI{scheme: scheme, host: host, userinfo: nil, query: query, fragment: nil}
      when is_binary(host) and host != "" ->
        normalized_host = host |> String.downcase() |> String.trim_trailing(".")

        cond do
          not allow_query? and not is_nil(query) ->
            {:error, :invalid_url}

          scheme == "https" ->
            validate_host(normalized_host, allow_private_ips?, resolve_dns?)

          scheme == "http" and allow_localhost_http? and normalized_host in @localhost_hosts ->
            :ok

          true ->
            {:error, :insecure_scheme}
        end

      _ ->
        {:error, :invalid_url}
    end
  end

  def validate_url(_url, _opts), do: {:error, :invalid_url}

  defp validate_host(_host, true, _resolve_dns?), do: :ok

  defp validate_host(host, false, resolve_dns?) do
    bare_host = host |> String.trim_leading("[") |> String.trim_trailing("]")

    cond do
      bare_host in @localhost_hosts or String.ends_with?(bare_host, ".localhost") ->
        {:error, :private_host_blocked}

      match?({:ok, _}, :inet.parse_address(String.to_charlist(bare_host))) ->
        {:ok, ip} = :inet.parse_address(String.to_charlist(bare_host))
        if private_ip?(ip), do: {:error, :private_host_blocked}, else: :ok

      resolve_dns? ->
        resolve_and_check_host(bare_host)

      true ->
        :ok
    end
  end

  defp resolve_and_check_host(host) do
    charlist = String.to_charlist(host)

    ipv4 =
      case :inet.getaddrs(charlist, :inet) do
        {:ok, addrs} -> addrs
        {:error, _} -> []
      end

    ipv6 =
      case :inet.getaddrs(charlist, :inet6) do
        {:ok, addrs} -> addrs
        {:error, _} -> []
      end

    addrs = ipv4 ++ ipv6

    cond do
      addrs == [] -> {:error, :dns_resolution_failed}
      Enum.any?(addrs, &private_ip?/1) -> {:error, :private_host_blocked}
      true -> :ok
    end
  end

  def private_ip?({0, _, _, _}), do: true
  def private_ip?({10, _, _, _}), do: true
  def private_ip?({100, b, _, _}) when b in 64..127, do: true
  def private_ip?({127, _, _, _}), do: true
  def private_ip?({169, 254, _, _}), do: true
  def private_ip?({172, b, _, _}) when b in 16..31, do: true
  def private_ip?({192, 168, _, _}), do: true
  def private_ip?({198, b, _, _}) when b in 18..19, do: true
  def private_ip?({a, _, _, _}) when a >= 224, do: true
  def private_ip?({_, _, _, _}), do: false

  def private_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  def private_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true

  def private_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    private_ip?({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})
  end

  def private_ip?({a, _, _, _, _, _, _, _}) when (a &&& 0xFE00) == 0xFC00, do: true
  def private_ip?({a, _, _, _, _, _, _, _}) when (a &&& 0xFFC0) == 0xFE80, do: true
  def private_ip?({a, _, _, _, _, _, _, _}) when (a &&& 0xFF00) == 0xFF00, do: true
  def private_ip?({_, _, _, _, _, _, _, _}), do: false
  def private_ip?(_), do: true
end
