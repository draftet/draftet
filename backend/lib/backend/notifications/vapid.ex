defmodule Backend.Notifications.Vapid do
  @moduledoc """
  VAPID (RFC 8292) key management and ES256 JWT signing for Web Push.

  Uses `WEB_PUSH_VAPID_PUBLIC_KEY` and `WEB_PUSH_VAPID_PRIVATE_KEY` when configured via
  application env, or auto-generates and persists a P-256 keypair in `push_vapid_keys` so
  self-hosted instances have working Web Push out of the box.
  """

  alias Backend.Notifications.VapidKey
  alias Backend.Repo

  @key_id "default"
  @default_subject "mailto:notifications@localhost"

  @doc "Returns `%{public_key, private_key, subject}` (base64url raw P-256 keys)."
  def get_or_create_keys! do
    case configured_keys() do
      {:ok, keys} ->
        keys

      :none ->
        case Repo.get(VapidKey, @key_id) do
          %VapidKey{} = existing ->
            %{
              public_key: existing.public_key,
              private_key: existing.private_key,
              subject: existing.subject
            }

          nil ->
            {pub, priv} = generate_keypair()
            subject = configured_subject()

            changeset =
              VapidKey.changeset(%VapidKey{}, %{
                id: @key_id,
                public_key: pub,
                private_key: priv,
                subject: subject
              })

            case Repo.insert(changeset, on_conflict: :nothing) do
              {:ok, _} ->
                record = Repo.get!(VapidKey, @key_id)

                %{
                  public_key: record.public_key,
                  private_key: record.private_key,
                  subject: record.subject
                }

              {:error, _} ->
                record = Repo.get!(VapidKey, @key_id)

                %{
                  public_key: record.public_key,
                  private_key: record.private_key,
                  subject: record.subject
                }
            end
        end
    end
  end

  @doc "Generates a new P-256 VAPID keypair as `{public_b64url, private_b64url}`."
  def generate_keypair do
    {pub, priv} = :crypto.generate_key(:ecdh, :prime256v1)
    {Base.url_encode64(pub, padding: false), Base.url_encode64(priv, padding: false)}
  end

  @doc """
  Builds the RFC 8292 `Authorization` header value (`vapid t=<jwt>, k=<pub>`) for `endpoint`.
  """
  def authorization_header(endpoint, keys \\ nil, opts \\ []) do
    keys = keys || get_or_create_keys!()
    now = Keyword.get(opts, :now, System.system_time(:second))
    ttl = Keyword.get(opts, :ttl_seconds, 12 * 3600)
    aud = endpoint_origin(endpoint)

    header = %{"typ" => "JWT", "alg" => "ES256"} |> Jason.encode!() |> b64url()

    claims =
      %{"aud" => aud, "exp" => now + ttl, "sub" => keys.subject}
      |> Jason.encode!()
      |> b64url()

    signing_input = header <> "." <> claims
    priv_raw = Base.url_decode64!(keys.private_key, padding: false)
    der_sig = :crypto.sign(:ecdsa, :sha256, signing_input, [priv_raw, :prime256v1])
    raw_sig = der_to_raw_es256(der_sig)
    jwt = signing_input <> "." <> b64url(raw_sig)

    "vapid t=#{jwt}, k=#{keys.public_key}"
  end

  @doc "Converts an ASN.1 DER ECDSA P-256 signature to raw 64-byte IEEE P1363 `(r || s)`."
  def der_to_raw_es256(<<0x30, _len, 0x02, r_len, r::binary-size(r_len), 0x02, s_len, s::binary-size(s_len)>>) do
    pad32(r) <> pad32(s)
  end

  def der_to_raw_es256(<<0x30, 0x81, _len, 0x02, r_len, r::binary-size(r_len), 0x02, s_len, s::binary-size(s_len)>>) do
    pad32(r) <> pad32(s)
  end

  defp pad32(bin) do
    stripped = strip_leading_zeros(bin)
    len = byte_size(stripped)

    cond do
      len == 32 -> stripped
      len < 32 -> :binary.copy(<<0>>, 32 - len) <> stripped
      true -> binary_part(stripped, len - 32, 32)
    end
  end

  defp strip_leading_zeros(<<0, rest::binary>>) when byte_size(rest) > 0,
    do: strip_leading_zeros(rest)

  defp strip_leading_zeros(bin), do: bin

  defp endpoint_origin(endpoint) do
    uri = URI.parse(endpoint)
    scheme = uri.scheme || "https"
    host = uri.host || ""

    default_port =
      case scheme do
        "https" -> 443
        "http" -> 80
        _ -> nil
      end

    if uri.port && uri.port != default_port do
      "#{scheme}://#{host}:#{uri.port}"
    else
      "#{scheme}://#{host}"
    end
  end

  defp configured_keys do
    config = Application.get_env(:backend, Backend.Notifications.Push, [])
    pub = Keyword.get(config, :vapid_public_key)
    priv = Keyword.get(config, :vapid_private_key)

    if is_binary(pub) and pub != "" and is_binary(priv) and priv != "" do
      {:ok, %{public_key: pub, private_key: priv, subject: configured_subject()}}
    else
      :none
    end
  end

  defp configured_subject do
    config = Application.get_env(:backend, Backend.Notifications.Push, [])

    case Keyword.get(config, :vapid_subject) do
      s when is_binary(s) and s != "" -> s
      _ -> @default_subject
    end
  end

  defp b64url(bin), do: Base.url_encode64(bin, padding: false)
end
