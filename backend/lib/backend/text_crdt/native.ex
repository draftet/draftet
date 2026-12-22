defmodule Backend.TextCrdt.Native do
  @moduledoc """
  NIF bindings to the block text CRDT (`native/text_crdt_nif`).

  States, updates and versions (encoded frontiers) are Loro binaries. `merge/3` and
  `set_plain_text/3` return `{:ok, {state, text, spans_json, version}}`, `trim/2` returns
  `{:ok, state}` and `spans_update/3` `{:ok, update}`; errors are `{:error, reason}`.
  """

  use Rustler, otp_app: :backend, crate: "text_crdt_nif", mode: :release

  def merge(_state, _update, _limits), do: :erlang.nif_error(:nif_not_loaded)
  def set_plain_text(_state, _text, _limits), do: :erlang.nif_error(:nif_not_loaded)
  def trim(_state, _version), do: :erlang.nif_error(:nif_not_loaded)
  def spans_update(_state, _spans_json, _limits), do: :erlang.nif_error(:nif_not_loaded)
end
