defmodule Backend.Accounts.SecretBox do
  @moduledoc false

  alias Plug.Crypto.{KeyGenerator, MessageEncryptor}

  @aad "workspace-auth-connection:v1"
  @salt "workspace auth connection encryption"

  def encrypt(value) when is_binary(value) do
    value
    |> MessageEncryptor.encrypt(@aad, key(), "")
    |> :erlang.iolist_to_binary()
  end

  def decrypt(value) when is_binary(value) do
    MessageEncryptor.decrypt(value, @aad, key(), "")
  end

  defp key do
    BackendWeb.Endpoint.config(:secret_key_base)
    |> KeyGenerator.generate(@salt, iterations: 1_000, length: 32)
  end
end
