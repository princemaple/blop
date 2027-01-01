import Config

port = String.to_integer(System.get_env("PORT", "4040"))

# Loopback only: whoever can open the page can read the connected mailbox.
config :preview, PreviewWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: port],
  url: [host: "localhost", port: port],
  check_origin: ["//localhost", "//127.0.0.1"],
  server: true,
  secret_key_base: String.duplicate("blop-preview", 6),
  live_view: [signing_salt: "blop-preview"],
  pubsub_server: Preview.PubSub,
  # edits to blop itself are compiled on the next page load
  code_reloader: true,
  reloadable_apps: [:blop, :preview]

config :phoenix, :json_library, Jason

# Blop logs the IMAP traffic at debug level
config :logger, level: :debug
