defmodule Backend.Accounts.AuthenticationHardeningTest do
  use Backend.DataCase, async: false

  alias Backend.Accounts.AuthenticationRateLimit

  test "rate limits are atomic and return a retry interval" do
    discriminator = Ecto.UUID.generate()

    assert :ok = AuthenticationRateLimit.check("test", discriminator, 2, 60)
    assert :ok = AuthenticationRateLimit.check("test", discriminator, 2, 60)

    assert {:error, {:rate_limited, retry_after}} =
             AuthenticationRateLimit.check("test", discriminator, 2, 60)

    assert retry_after in 1..60
  end
end
