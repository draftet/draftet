defmodule Backend.Notifications.Push.WebPush do
  @moduledoc """
  RFC 8291 (`aes128gcm`) + RFC 8292 (VAPID) Web Push client using pure OTP `:crypto`.
  """

  alias Backend.Notifications.{PushSubscription, Vapid}

  @record_size 4096

  @doc """
  Encrypts `plaintext` (JSON binary) according to RFC 8291 (`aes128gcm`) for a subscriber's
  `p256dh` (base64url uncompressed 65-byte P-256 public key) and `auth` (base64url 16-byte secret).
  """
  def encrypt_payload(plaintext, p256dh_b64, auth_b64, opts \\ [])
      when is_binary(plaintext) and is_binary(p256dh_b64) and is_binary(auth_b64) do
    with {:ok, ua_pub} <- decode_b64url(p256dh_b64),
         {:ok, auth_secret} <- decode_b64url(auth_b64),
         true <- byte_size(ua_pub) == 65 and :binary.first(ua_pub) == 4,
         true <- byte_size(auth_secret) >= 16 do
      {as_pub, as_priv} =
        Keyword.get_lazy(opts, :ephemeral_keypair, fn ->
          :crypto.generate_key(:ecdh, :prime256v1)
        end)

      salt = Keyword.get_lazy(opts, :salt, fn -> :crypto.strong_rand_bytes(16) end)

      ecdh_secret = :crypto.compute_key(:ecdh, ua_pub, as_priv, :prime256v1)

      # RFC 8291 Section 3.3: IKM
      prk_key = hkdf_extract(auth_secret, ecdh_secret)
      key_info = "WebPush: info" <> <<0>> <> ua_pub <> as_pub
      ikm = hkdf_expand(prk_key, key_info, 32)

      # RFC 8188 Section 2.2-2.3: CEK and Nonce
      prk = hkdf_extract(salt, ikm)
      cek = hkdf_expand(prk, "Content-Encoding: aes128gcm" <> <<0>>, 16)
      nonce = hkdf_expand(prk, "Content-Encoding: nonce" <> <<0>>, 12)

      # Final record delimiter 0x02
      padded = plaintext <> <<2>>
      {ciphertext, tag} = :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, padded, <<>>, true)

      header = salt <> <<@record_size::32-big, byte_size(as_pub)::8>> <> as_pub
      {:ok, header <> ciphertext <> tag}
    else
      _ -> {:error, :invalid_subscription_keys}
    end
  end

  @doc """
  Sends a Web Push notification to `subscription`.

  Returns:
  - `:ok` on HTTP 2xx
  - `{:error, :gone}` on HTTP 404 or 410 (caller should prune the stale subscription)
  - `{:error, reason}` on other failures
  """
  def send(%PushSubscription{platform: "web"} = sub, payload_map, opts \\ [])
      when is_map(payload_map) do
    plaintext = Jason.encode!(payload_map)

    with {:ok, body} <- encrypt_payload(plaintext, sub.p256dh, sub.auth) do
      keys = Keyword.get(opts, :vapid_keys) || Vapid.get_or_create_keys!()
      auth_header = Vapid.authorization_header(sub.endpoint, keys)
      ttl = Keyword.get(opts, :ttl, 86_400)
      urgency = Keyword.get(opts, :urgency, "normal")

      headers = [
        {"authorization", auth_header},
        {"content-encoding", "aes128gcm"},
        {"content-type", "application/octet-stream"},
        {"ttl", Integer.to_string(ttl)},
        {"urgency", urgency}
      ]

      http_client = Keyword.get(opts, :http_client, &default_http_post/3)

      case http_client.(sub.endpoint, body, headers) do
        {:ok, %{status: status}} when status in 200..299 ->
          :ok

        {:ok, %{status: status}} when status in [404, 410] ->
          {:error, :gone}

        {:ok, %{status: status, body: resp_body}} ->
          {:error, {:http_status, status, to_string(resp_body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp default_http_post(url, body, headers) do
    Req.post(url,
      body: body,
      headers: headers,
      retry: false,
      receive_timeout: 10_000,
      connect_options: [timeout: 5_000]
    )
  end

  defp hkdf_extract(salt, ikm) do
    :crypto.mac(:hmac, :sha256, salt, ikm)
  end

  defp hkdf_expand(prk, info, length) when length <= 32 do
    :crypto.mac(:hmac, :sha256, prk, info <> <<1>>)
    |> binary_part(0, length)
  end

  defp decode_b64url(str) do
    case Base.url_decode64(str, padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> Base.url_decode64(str)
    end
  end
end
