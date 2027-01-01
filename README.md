# Blop

_blop, a new email just dropped..._

IMAP Client for Elixir

## Installation

```elixir
def deps do
  [
    {:blop, "~> 0.4"}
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

[`dev`](https://github.com/princemaple/blop/tree/main/dev) has a small Phoenix app with a mailbox
page for trying out changes to Blop.
