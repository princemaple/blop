defmodule Preview.FakeServer do
  @moduledoc """
  An IMAP server that misbehaves on purpose, for what a real one rarely does.

  Every folder is a scenario, and the message in it says what to do and what should happen. To add
  one, add it to `@scenarios` and give its folder a clause of `append/3`, `idle/3` or `body/3`.
  Nothing is stored. It understands just enough IMAP for the preview.
  """
  use Task, restart: :permanent

  require Logger

  @scenarios [
    {"INBOX", "Start here",
     "Each folder is a server that misbehaves in its own way. Open the message in it to see what " <>
       "to do and what should happen. This folder behaves, but nothing you append is stored."},
    {"Append rejected", "Append a message here",
     "The server refuses it and reports new mail in the same packet.\r\n\r\n" <>
       "Expected: a NO error, and you stay connected."},
    {"Append odd status", "Append a message here",
     "Before asking for the message, the server sends a notice ending in {0}, which looks like " <>
       "the start of a literal.\r\n\r\nExpected: it is accepted at once. It is not stored."},
    {"Append cut off", "Append a message here",
     "The server hangs up after asking for the message.\r\n\r\n" <>
       "Expected: an error and the login form, without a wait."},
    {"Idle ended early", "Watch this folder with IDLE",
     "After two seconds the server ends IDLE itself, with its reply split inside the tag.\r\n\r\n" <>
       "Expected: watching goes on, with a new Client.idle() in the calls every two seconds. " <>
       "The terminal shows a warning if Blop sends a stray DONE."},
    {"Slow body", "Open me, it takes 40 seconds",
     "This arrived at 10 KB/s, longer than the 30 second timeout.\r\n\r\n" <>
       "Expected: it loads, because data kept arriving.\r\n\r\n"},
    {"Body trickle", "Open me, it fails after 30 seconds",
     "The server sends one byte a second.\r\n\r\n" <>
       "Expected: :timeout and the login form, so you should never read this."}
  ]

  @doc "The account that connects to this server."
  def account do
    %{
      host: "localhost",
      port: :persistent_term.get(__MODULE__),
      tls: false,
      username: "fake",
      password: "fake",
      label: "fake server"
    }
  end

  def start_link(_), do: Task.start_link(__MODULE__, :listen, [])

  @doc false
  def listen do
    options = [:binary, packet: :line, active: false, nodelay: true, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(0, options)
    {:ok, port} = :inet.port(listener)
    :persistent_term.put(__MODULE__, port)
    accept(listener)
  end

  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)

    {:ok, pid} =
      Task.start(fn ->
        receive do: (:go -> :ok)
        send_line(socket, "* OK fake server ready")
        serve(socket, "INBOX")
      end)

    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
    accept(listener)
  end

  defp serve(socket, folder) do
    with {:ok, line} <- :gen_tcp.recv(socket, 0) do
      {tag, command, args} = parse(line)

      case reply(command, args, tag, folder, socket) do
        {:folder, folder} -> serve(socket, folder)
        :close -> :gen_tcp.close(socket)
        _ -> serve(socket, folder)
      end
    end
  end

  defp parse(line) do
    case line |> String.trim() |> String.split(" ", parts: 3) do
      [tag, command, args] -> {tag, String.upcase(command), args}
      [tag, command] -> {tag, String.upcase(command), ""}
      [tag] -> {tag, "", ""}
    end
  end

  defp reply("LOGIN", _args, tag, _folder, socket), do: send_line(socket, "#{tag} OK logged in")

  defp reply("LIST", _args, tag, _folder, socket) do
    for {name, _, _} <- @scenarios, do: send_line(socket, ~s|* LIST () "/" "#{name}"|)
    send_line(socket, "#{tag} OK done")
  end

  defp reply("SELECT", args, tag, _folder, socket) do
    name = String.trim(args, ~s("))

    if List.keymember?(@scenarios, name, 0) do
      send_line(socket, "* 1 EXISTS\r\n#{tag} OK done")
      {:folder, name}
    else
      send_line(socket, "#{tag} NO no such folder")
    end
  end

  defp reply("FETCH", args, tag, folder, socket) do
    [_sequence, item] = String.split(args, " ", parts: 2)

    case String.upcase(item) do
      "BODYSTRUCTURE" ->
        structure = ~s|("TEXT" "PLAIN" ("CHARSET" "utf-8") NIL NIL "8BIT" 1 1)|
        send_line(socket, "* 1 FETCH (BODYSTRUCTURE #{structure})")

      "(FLAGS BODY.PEEK[HEADER])" ->
        literal(socket, "FLAGS (\\Seen) BODY[HEADER]", header(folder))

      "BODY.PEEK[HEADER]" ->
        literal(socket, "BODY[HEADER]", header(folder))

      "BODY.PEEK[" <> section ->
        {_, _, text} = List.keyfind(@scenarios, folder, 0)
        body(folder, "BODY[#{section}", text, socket)
    end

    send_line(socket, "#{tag} OK done")
  end

  # the folder comes with the command, which has the size of the message at its end
  defp reply("APPEND", args, tag, _folder, socket) do
    [_, folder, size] = Regex.run(~r/\A"([^"]*)".*\{(\d+)\}\z/, args)
    append(folder, socket, {tag, String.to_integer(size)})
  end

  defp reply("IDLE", _args, tag, folder, socket) do
    send_line(socket, "+ idling")
    idle(folder, socket, tag)
  end

  defp reply("LOGOUT", _args, tag, _folder, socket) do
    send_line(socket, "* BYE\r\n#{tag} OK done")
    :close
  end

  defp reply("", _args, "DONE", _folder, socket) do
    Logger.warning("Fake server: Blop sent a DONE after IDLE had ended")
    send_line(socket, "DONE BAD not idling")
  end

  defp reply("STORE", _args, tag, _folder, socket), do: send_line(socket, "#{tag} OK not stored")
  defp reply(_command, _args, tag, _folder, socket), do: send_line(socket, "#{tag} NO not here")

  defp append("Append rejected", socket, {tag, _size}) do
    send_line(socket, "#{tag} NO over quota\r\n* 2 EXISTS")
  end

  defp append("Append odd status", socket, {tag, size}) do
    send_line(socket, "* OK notice {0}\r\n+ ready")
    accept_message(socket, tag, size)
  end

  defp append("Append cut off", socket, _) do
    send_line(socket, "+ ready")
    :close
  end

  defp append(_folder, socket, {tag, size}) do
    send_line(socket, "+ ready")
    accept_message(socket, tag, size)
  end

  defp accept_message(socket, tag, size) do
    :ok = :inet.setopts(socket, packet: :raw)

    # the message is followed by a line end
    with {:ok, _message} <- :gen_tcp.recv(socket, size + 2) do
      :ok = :inet.setopts(socket, packet: :line)
      send_line(socket, "#{tag} OK accepted, not stored")
    end
  end

  defp idle("Idle ended early", socket, tag) do
    Process.sleep(2_000)
    {start, rest} = String.split_at(tag, 2)
    :gen_tcp.send(socket, start)
    Process.sleep(100)
    send_line(socket, rest <> " OK enough idling")
  end

  defp idle(_folder, socket, tag) do
    with {:ok, _done} <- :gen_tcp.recv(socket, 0), do: send_line(socket, "#{tag} OK done")
  end

  defp body("Slow body", item, text, socket) do
    line = "Data keeps arriving, so the deadline keeps moving.\r\n"
    data = binary_part(text <> String.duplicate(line, 8_000), 0, 400_000)
    :gen_tcp.send(socket, "* 1 FETCH (#{item} {#{byte_size(data)}}\r\n")
    drip(socket, data, 4_000, 400)
    send_line(socket, ")")
  end

  defp body("Body trickle", item, text, socket) do
    :gen_tcp.send(socket, "* 1 FETCH (#{item} {#{byte_size(text)}}\r\n")
    drip(socket, text, 1, 1_000)
    send_line(socket, ")")
  end

  defp body(_folder, item, text, socket), do: literal(socket, item, text)

  # stops when the client hangs up
  defp drip(_socket, "", _size, _pause), do: :ok

  defp drip(socket, data, size, pause) do
    {now, later} = :erlang.split_binary(data, size)

    with :ok <- :gen_tcp.send(socket, now) do
      Process.sleep(pause)
      drip(socket, later, size, pause)
    end
  end

  defp header(folder) do
    {_, subject, _} = List.keyfind(@scenarios, folder, 0)

    "From: Fake server <fake@example.com>\r\nTo: Developer <dev@example.com>\r\n" <>
      "Subject: #{subject}\r\nDate: Fri, 01 Jan 2027 00:00:00 +0000\r\n" <>
      "Content-Type: text/plain; charset=utf-8\r\n\r\n"
  end

  defp literal(socket, item, data) do
    send_line(socket, "* 1 FETCH (#{item} {#{byte_size(data)}}\r\n#{data})")
  end

  defp send_line(socket, line), do: :gen_tcp.send(socket, line <> "\r\n")
end
