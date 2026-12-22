defmodule Backend.TestSupport.FakeOidcStrategy do
  def authorize_url(config) do
    send(self(), {:authorize_config, config})

    {:ok,
     %{
       url: "https://identity.example.test/authorize?state=state",
       session_params: %{state: "state", nonce: "nonce", code_verifier: "verifier"}
     }}
  end

  def callback(config, params) do
    send(self(), {:callback_config, config, params})

    verified? = params["test_email_unverified"] != "true"

    {:ok,
     %{
       user: %{
         "sub" => "oidc-subject",
         "email" => "member@example.test",
         "email_verified" => verified?,
         "name" => "OIDC Member"
       }
     }}
  end
end
