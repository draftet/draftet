defmodule Backend.Accounts.AuthenticationDiagnostics do
  @moduledoc false

  def reason(%Assent.CallbackCSRFError{}), do: "oidc_state_mismatch"
  def reason(%Assent.CallbackError{}), do: "oidc_provider_error"
  def reason({name, _detail}) when is_atom(name), do: Atom.to_string(name)
  def reason(value) when is_atom(value), do: Atom.to_string(value)
  def reason(%{__struct__: module}), do: module |> Module.split() |> List.last()
  def reason(_value), do: "unknown_error"
end
