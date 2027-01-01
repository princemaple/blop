# Blop

_blop, a new email just dropped..._

IMAP Client for Elixir

## Installation

```elixir
def deps do
  [
    {:blop, "~> 0.6"}
  ]
end
```

## Usage

```elixir
alias Blop.Client

{:ok, client} = Client.new(
  host: "imap.my.host",
  port: 993,
  login: {"me@my.host", "my_strong_password"}
)
```

Append a message (using string or `Mail` struct):

```elixir
Client.append(client, "INBOX", "Subject: Hello\r\n\r\nWorld!")

message =
  Mail.build_multipart()
  |> Mail.put_to("me@my.host")
  |> Mail.put_subject("Hello")
  |> Mail.put_text("World!")

Client.append(client, "INBOX", message)
```

Select a mailbox and fetch messages:

```elixir
Client.select(client, "INBOX")

Client.fetch(client, "1:5")
```

Create a mailbox and list them:

```elixir
Client.create(client, "New Mailbox")
Client.list(client)
```

Get a message when new mail arrives, with a process that keeps its own connection and connects
again when it is lost:

```elixir
children = [
  {Blop.Watcher,
   client: fn -> [host: "imap.my.host", login: {"me@my.host", "my_strong_password"}] end,
   mailbox: "INBOX",
   notify: MyApp.Mail}
]

# MyApp.Mail receives
{:blop, :updated, "INBOX", [{"EXISTS", 24}]}
```

See `Blop.Watcher` for the other messages and the options.

Keep a list of favourite mailboxes on the server. This does not report new mail:

```elixir
Client.subscribe(client, "New Mailbox")
Client.list_subscribed(client)
Client.unsubscribe(client, "New Mailbox")
```

Read the MIME tree of a message and download a single part instead of the whole message:

```elixir
{:ok, structure} = Client.fetch_structure(client, 1)

attachment =
  structure
  |> Blop.Structure.flatten()
  |> Enum.find(&match?({"attachment", _}, &1.disposition))

# attachment.section => "2", attachment.encoding => "base64"
# attachment.disposition => {"attachment", %{"filename" => "report.pdf"}}

{:ok, bytes} = Client.fetch_section(client, 1, attachment.section)
pdf = Blop.Structure.decode(bytes, attachment.encoding)
```

`fetch_section/3` uses `BODY.PEEK`, so the message is not marked as seen. Bytes are returned in
the part's transfer encoding and are not converted from its charset.

## Development

Working on Blop? [`dev`](https://github.com/princemaple/blop/tree/main/dev) has a preview app: a
mailbox page, built with Phoenix LiveView, that runs on your copy of Blop.

```sh
docker compose up -d mail   # optional: a local GreenMail server
cd dev
mix deps.get
mix run --no-halt           # http://localhost:4040
```

- Edit Blop's source and refresh the page to try the change.
- See every `Blop.Client` call with its time and result, and the IMAP traffic in the terminal.
- Load sample messages, or connect to the built-in fake server to see how Blop handles one that
  misbehaves.

The [preview's README](https://github.com/princemaple/blop/blob/main/dev/README.md) has screenshots
and explains where things are. Run Blop's own tests with `mix test`, and add `--include integration`
when the servers of `docker compose up -d` are running.
