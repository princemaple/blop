defmodule PreviewWeb.Layout do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>Blop preview</title>
        <script
          src="https://cdn.jsdelivr.net/npm/@tailwindcss/browser@4.3.5/dist/index.global.js"
          integrity="sha384-t+qLIxS5zM/KF99/doWY+dxTsavdvgayaZt8A9ntLsUjEkiXzYl5M3Ij8zVFPL9j"
          crossorigin="anonymous"
        >
        </script>
        <script defer src="/js/phoenix/phoenix.min.js">
        </script>
        <script defer src="/js/live_view/phoenix_live_view.min.js">
        </script>
        <script type="module">
          const token = document.querySelector("meta[name='csrf-token']").content
          new LiveView.LiveSocket("/live", Phoenix.Socket, {params: {_csrf_token: token}}).connect()
        </script>
      </head>
      <body class="h-dvh overflow-hidden bg-slate-100 text-slate-800">{@inner_content}</body>
    </html>
    """
  end
end

defmodule PreviewWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_root_layout, html: {PreviewWeb.Layout, :root}
  end

  scope "/", PreviewWeb do
    pipe_through :browser
    live "/", MailboxLive
  end

  # message content sets its own headers, so it has no browser pipeline
  scope "/", PreviewWeb do
    get "/body", MessageController, :body
    get "/part", MessageController, :part
    get "/source", MessageController, :source
  end
end

defmodule PreviewWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :preview

  @session [store: :cookie, key: "_blop_preview", signing_salt: "blop-preview", same_site: "Lax"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]]

  plug Plug.Static, at: "/js/phoenix", from: {:phoenix, "priv/static"}
  plug Plug.Static, at: "/js/live_view", from: {:phoenix_live_view, "priv/static"}

  if code_reloading?, do: plug(Phoenix.CodeReloader)

  plug Plug.Parsers, parsers: [:urlencoded]
  plug Plug.Session, @session
  plug PreviewWeb.Router
end
