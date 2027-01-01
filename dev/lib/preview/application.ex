defmodule Preview.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    children = [
      {Phoenix.PubSub, name: Preview.PubSub},
      Preview.FakeServer,
      Preview.Session,
      PreviewWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Preview.Supervisor)
  end
end
