defmodule BackendWeb.Presence do
  @moduledoc """
  Who is on a page and where their cursor is. Each browser tab tracks itself on the page's
  channel under its own presence id; see `BackendWeb.PageChannel`.
  """

  use Phoenix.Presence, otp_app: :backend, pubsub_server: Backend.PubSub
end
