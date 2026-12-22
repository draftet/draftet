defmodule BackendWeb.SessionSocket do
  def id_from_token_hash(token_hash) when is_binary(token_hash) do
    digest = Base.url_encode64(token_hash, padding: false)
    "workspace_sessions:#{digest}"
  end

  def id_from_encoded_token(token) when is_binary(token) do
    with {:ok, decoded} <- Base.url_decode64(token, padding: false) do
      :sha256
      |> :crypto.hash(decoded)
      |> id_from_token_hash()
    else
      :error -> nil
    end
  end
end
