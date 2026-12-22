defmodule Backend.Accounts.AuthUrls do
  def oidc_callback(connection_id), do: public_url("/auth/oidc/callback/#{connection_id}")
  def oidc_test(token), do: public_url("/auth/oidc/test/#{token}")

  def oidc_backchannel_logout(connection_id),
    do: public_url("/auth/oidc/backchannel-logout/#{connection_id}")

  def scim_base, do: public_url("/scim/v2")

  defp public_url(path) do
    :backend
    |> Application.fetch_env!(:public_url)
    |> String.trim_trailing("/")
    |> Kernel.<>(path)
  end
end
