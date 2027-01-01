defmodule Blop.Client do
  alias Blop.{Parser, Request, Response, Socket, Client, Mailbox}

  require Logger

  @min_bytes_per_ms 8

  defstruct [
    :conn,
    :capability,
    selected_mailbox: nil,
    mailboxes: [],
    logged_in: false,
    closed: false,
    tag_number: 1,
    timeout: 30_000
  ]

  @moduledoc """
  ## Blop Client

  It's supposed to be used in a GenServer. It starts a linked Agent to hold to the client state.

  client = Client.new host: "imap.my.provider.com"
  Client.login(client, "my@provider.com", "my-unique-password")
  Client.list(client)
  Client.select(client, "INBOX")
  Client.fetch(client, "1:5")
  """

  @doc """
  Create a new IMAP client.

  Accepted options:

  - `:host` - The hostname of the IMAP server. (required)
  - `:port` - The port of the IMAP server. Default is 993.
  - `:socket_module` - The socket module to use. Default is `:ssl`.
  - `:login` - A tuple with the username and password. This will be used to log in automatically
    after the client is created. Users can also call `Client.login/3` manually.
  - `:timeout` - Milliseconds for the connection and greeting together, then for each
    command. A reply that keeps arriving at 8 KB/s or more may take longer, so large fetches
    are not cut off, but a trickle of data does not extend the time.
    APPEND gets a fresh timeout once the message is sent. IDLE waits indefinitely for an
    update and gets a fresh timeout for DONE.
    Default is 30_000. Pass `:infinity` to wait forever.

  Returns `{:ok, client}`, or `{:error, reason}` when the connection, the greeting or the
  automatic login fails. After a timeout or socket error the client closes the socket
  when supported and further commands return `{:error, :closed}`.

  Connection options:

  For example when using `:ssl`

  - `:ssl` - A list of options to pass to `:ssl.connect/4`. Default is `[:binary, active: false, cacertfile: CAStore.file_path()]`.
  """
  def new(opts) do
    opts = Enum.into(opts, %{})

    host = Map.fetch!(opts, :host)
    port = Map.get(opts, :port, 993)

    socket_module = Map.get(opts, :socket_module, :ssl)

    conn_opts =
      case socket_module do
        :ssl ->
          [
            :binary
            | Keyword.merge(
                [active: false, cacertfile: CAStore.file_path()],
                Map.get(opts, :ssl, [])
              )
          ]

        other ->
          Map.get(opts, other, [])
      end

    timeout = Map.get(opts, :timeout, 30_000)
    deadline = deadline(timeout)

    with {:ok, conn} <- Socket.connect(socket_module, to_charlist(host), port, conn_opts, timeout),
         conn = {socket_module, conn},
         {:ok, capability, _} <- receive_line(%{conn: conn, agent: nil, deadline: deadline}),
         {:ok, client} <-
           Agent.start_link(fn ->
             %Client{conn: conn, capability: capability, timeout: timeout}
           end) do
      case Map.get(opts, :login) do
        {username, password} ->
          case __MODULE__.login(client, username, password) do
            :ok ->
              {:ok, client}

            {:error, reason} ->
              unless info(client, :closed), do: Socket.close(conn)
              Agent.stop(client)
              {:error, reason}
          end

        nil ->
          {:ok, client}
      end
    end
  end

  defp logged_in(client) do
    Agent.get(client, fn
      %{closed: true} -> {:error, :closed}
      state -> state.logged_in
    end)
  end

  @doc """
  Log the client in to the server with the given username and password.
  """
  def login(client, username, password) do
    with {:ok, _} <- Client.exec(client, Request.login(username, password)) do
      Agent.update(client, &Map.put(&1, :logged_in, true))
    end
  end

  @doc """
  Return the client state.
  """
  def info(client) do
    Agent.get(client, & &1)
  end

  def info(client, key) do
    Agent.get(client, &get_in(&1, [Access.key!(key)]))
  end

  @doc """
  Perform a LIST command on the server to get a list of mailboxes.
  """
  def list(client, reference \\ ~s|""|, mailbox \\ "*") do
    with true <- logged_in(client),
         {:ok, list} <- Client.exec(client, Request.list(reference, mailbox)) do
      mailboxes(list)
    end
    |> tap(fn
      mailboxes when is_list(mailboxes) ->
        Agent.update(client, &Map.put(&1, :mailboxes, mailboxes))

      _error ->
        :ok
    end)
  end

  @doc """
  Perform a SELECT command on a mailbox. Sets the currently selected mailbox in the client state.
  """
  def select(client, mailbox_name) do
    do_select_or_examine(client, mailbox_name, Request.select(inspect(mailbox_name)))
  end

  @doc """
  Perform a EXAMINE command on a mailbox. Sets the currently selected mailbox in the client state.
  """
  def examine(client, mailbox_name) do
    do_select_or_examine(client, mailbox_name, Request.examine(inspect(mailbox_name)))
  end

  defp do_select_or_examine(client, mailbox_name, cmd) do
    with true <- logged_in(client),
         {:ok, resp} <- Client.exec(client, cmd) do
      mailbox_status =
        Enum.reduce(resp, %{}, fn
          {"EXISTS", n}, acc -> Map.put(acc, :exists, n)
          {"RECENT", n}, acc -> Map.put(acc, :recent, n)
          _, acc -> acc
        end)

      Agent.update(client, fn state ->
        update_in(
          state,
          [Access.key!(:mailboxes), Mailbox.find(mailbox_name)],
          &Map.merge(&1, mailbox_status)
        )
      end)

      mailbox =
        Agent.get(
          client,
          &get_in(&1, [Access.key!(:mailboxes), Mailbox.find(mailbox_name)])
        )

      Agent.update(client, &Map.put(&1, :selected_mailbox, mailbox))

      mailbox
    end
  end

  @doc """
  Create a new mailbox.
  """
  def create(client, mailbox) do
    with true <- logged_in(client),
         {:ok, _resp} <- Client.exec(client, Request.create(inspect(mailbox))) do
      :ok
    end
  end

  @doc """
  Add a mailbox to the list of subscribed mailboxes, which the server keeps for the account.

  Mail clients use the list to choose the mailboxes they show. Subscribing does not report new
  mail, see `idle/1` for that.
  """
  @spec subscribe(pid(), String.t()) :: :ok | {:error, term} | false
  def subscribe(client, mailbox) do
    with true <- logged_in(client),
         {:ok, _resp} <- Client.exec(client, Request.subscribe(inspect(mailbox))) do
      :ok
    end
  end

  @doc """
  Remove a mailbox from the list of subscribed mailboxes. The mailbox itself is kept.
  """
  @spec unsubscribe(pid(), String.t()) :: :ok | {:error, term} | false
  def unsubscribe(client, mailbox) do
    with true <- logged_in(client),
         {:ok, _resp} <- Client.exec(client, Request.unsubscribe(inspect(mailbox))) do
      :ok
    end
  end

  @doc """
  Perform a LSUB command on the server to get the subscribed mailboxes.

  A server may still list a subscribed mailbox that has been deleted. Unlike `list/3`, this does
  not change the mailboxes in the client state, so use `list/3` before `select/2`.
  """
  @spec list_subscribed(pid(), String.t(), String.t()) ::
          [%Mailbox{}] | {:error, term} | false
  def list_subscribed(client, reference \\ ~s|""|, mailbox \\ "*") do
    with true <- logged_in(client),
         {:ok, list} <- Client.exec(client, Request.lsub(reference, mailbox)) do
      mailboxes(list)
    end
  end

  defp mailboxes(list) do
    for {:mailbox, name, delimiter, flags} <- list do
      %Mailbox{name: name, delimiter: delimiter, flags: flags}
    end
  end

  @doc """
  Perform a FETCH command on the server to get a list of messages.
  """
  @spec fetch(pid()) :: [Mail.Message.t()]
  def fetch(client) do
    with true <- logged_in(client) do
      fetch(client, info(client, :selected_mailbox).exists)
    end
  end

  @spec fetch(pid(), sequence_set :: String.t()) :: [Mail.Message.t()]
  def fetch(client, sequence_set) do
    do_fetch(client, Request.fetch(Request.sequence_set(sequence_set)))
  end

  @spec fetch(pid(), sequence_set :: String.t(), md_items_or_macro :: String.t()) ::
          [Mail.Message.t()]
  def fetch(client, sequence_set, md_items_or_macro) do
    do_fetch(client, Request.fetch(Request.sequence_set(sequence_set), md_items_or_macro))
  end

  defp do_fetch(client, cmd) do
    with true <- logged_in(client),
         {:ok, resp} <- Client.exec(client, cmd) do
      for %Mail.Message{} = message <- List.flatten(resp) do
        message
      end
    end
  end

  @doc """
  Fetch the MIME tree of one message without downloading its body.

  `sequence` is a message number or a sequence set such as `"3"` or `"1:5"`; for a set only the
  first message's structure is returned. See `Blop.Structure` for the shape of the result. Use
  `fetch_section/3` with the `:section` of a part to download it.

  Returns `{:error, :not_logged_in}` before login, `{:error, :not_found}` when no message matches,
  `{:error, {"NO" | "BAD", text}}` when the server refuses and `{:error, :invalid_sequence}` for a
  malformed sequence.

      {:ok, structure} = Client.fetch_structure(client, 1)
  """
  @spec fetch_structure(pid(), pos_integer() | String.t()) ::
          {:ok, Blop.Structure.t()} | {:error, term}
  def fetch_structure(client, sequence) do
    with {:ok, sequence} <- check_sequence(sequence),
         {:ok, raw} <- exec_raw(client, Request.fetch(sequence, "BODYSTRUCTURE")),
         {:ok, responses} <- Blop.Fetch.responses(raw) do
      case Blop.Fetch.attribute(responses, "BODYSTRUCTURE") do
        {:ok, list} when is_list(list) -> Blop.Structure.from_list(list)
        _ -> {:error, :not_found}
      end
    end
  end

  @doc """
  Download one part of a message with `BODY.PEEK[section]`, which does not set `\\Seen`.

  `section` is a part number from `Blop.Structure` such as `"1.2"`, optionally followed by `.MIME`,
  `.HEADER` or `.TEXT`, or just `"TEXT"` or `"HEADER"`. The bytes are returned exactly as the server
  sent them, still in the part's transfer encoding; decode them with `Blop.Structure.decode/2`.

  Returns `{:error, :invalid_section}` or `{:error, :invalid_sequence}` without contacting the
  server when an argument is malformed, and `{:error, :not_found}` when the server has no such
  part. `sequence` must select one message.

      {:ok, bytes} = Client.fetch_section(client, 1, "2")
  """
  @spec fetch_section(pid(), pos_integer() | String.t(), String.t()) ::
          {:ok, binary} | {:error, term}
  def fetch_section(client, sequence, section) do
    with {:ok, section} <- check_section(section),
         {:ok, sequence} <- check_sequence(sequence),
         {:ok, raw} <- exec_raw(client, Request.fetch(sequence, "BODY.PEEK[#{section}]")),
         {:ok, responses} <- Blop.Fetch.responses(raw) do
      case Blop.Fetch.attribute(responses, "BODY[#{section}]") do
        {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
        _ -> {:error, :not_found}
      end
    end
  end

  defp check_sequence(sequence) do
    sequence = Request.sequence_set(sequence)

    if Regex.match?(
         ~r/\A([1-9]\d*|\*)(:([1-9]\d*|\*))?(,([1-9]\d*|\*)(:([1-9]\d*|\*))?)*\z/,
         sequence
       ) do
      {:ok, sequence}
    else
      {:error, :invalid_sequence}
    end
  end

  defp check_section(section) when is_binary(section) do
    if Regex.match?(~r/\A([1-9]\d*(\.[1-9]\d*)*(\.(TEXT|MIME|HEADER))?|TEXT|HEADER)\z/i, section) do
      {:ok, String.upcase(section)}
    else
      {:error, :invalid_section}
    end
  end

  defp check_section(_), do: {:error, :invalid_section}

  # Replies the ABNF grammar cannot parse (nested BODYSTRUCTURE) or that are not messages (a part)
  # are cut out of the raw reply by the callers.
  defp exec_raw(client, req) do
    with true <- logged_in(client) || {:error, :not_logged_in},
         {:ok, command} <- start_command(client, req),
         {:ok, raw} <- imap_receive(command) do
      tagged_status(raw, command.tag)
    end
  end

  defp tagged_status(raw, tag) do
    # a literal can contain a line that looks tagged, the real one is the last
    case ~r/^#{Regex.escape(tag)} (OK|NO|BAD)(?: ([^\r]*))?\r$/m
         |> Regex.scan(raw)
         |> List.last() do
      [_, "OK" | _] -> {:ok, raw}
      [_, status, text] -> {:error, {status, text}}
      [_, status] -> {:error, {status, ""}}
      nil -> {:error, :bad_reply}
    end
  end

  @doc """
  Append a message to a mailbox.
  """
  def append(client, mailbox, content, flags \\ [], datetime \\ nil) do
    with true <- logged_in(client) do
      do_append(client, mailbox, content, flags, datetime)
    end
  end

  defp do_append(client, mailbox, content, flags, datetime) do
    content =
      if is_binary(content) do
        content
      else
        Mail.render(content)
      end

    size = byte_size(content)

    flags =
      if Enum.empty?(flags) do
        ""
      else
        "(" <> Enum.join(flags, " ") <> ") "
      end

    datetime =
      if datetime do
        # datetime should be formatted as "dd-Mon-yyyy hh:mm:ss +zzzz"
        ~s("#{datetime}") <> " "
      else
        ""
      end

    params = "#{inspect(mailbox)} #{flags}#{datetime}{#{size}}"

    with {:ok, command} <- start_command(client, Request.append(params)),
         {:ok, rest} <- receive_continuation(command),
         :ok <- imap_send_raw(command, content <> "\r\n") do
      # A slow upload must not use up the time to read the reply: the message may be stored.
      receive_response(%{command | deadline: deadline(command.timeout), byte_credit: 0}, rest)
    end
  end

  @doc """
  Enter IDLE state and wait for an update, for at most `timeout` milliseconds.

  When the time is up without an update, IDLE is ended and the result has only the server's final
  reply. The client can be used as usual after that. See `Blop.Watcher` to keep watching a mailbox.
  """
  def idle(client, timeout \\ :infinity) do
    with true <- logged_in(client),
         {:ok, command} <- start_command(client, Request.idle()),
         {:ok, rest} <- receive_continuation(command),
         {:ok, update} <- idle_update(command, rest, timeout),
         :ok <- maybe_send_done(command, update) do
      receive_response(%{command | deadline: deadline(command.timeout), byte_credit: 0}, update)
    end
  end

  # DONE after the server ended IDLE itself would be answered as a command of its own.
  defp maybe_send_done(command, update) do
    if tagged_reply_started?(update, command.tag <> " ") do
      :ok
    else
      imap_send_raw(command, "DONE\r\n")
    end
  end

  defp tagged_reply_started?(data, tag_part) do
    case scan_reply(data, tag_part, %{line: "", skip: 0}) do
      :done ->
        true

      {:more, %{line: line}} ->
        line != "" and
          (String.starts_with?(line, tag_part) or String.starts_with?(tag_part, line))
    end
  end

  # An update may already have arrived in the same read as the continuation.
  defp idle_update(command, "", timeout) do
    case Socket.recv(command.conn, timeout) do
      {:ok, update} ->
        {:ok, update}

      {:error, :timeout} when timeout != :infinity ->
        {:ok, ""}

      {:error, _} = error ->
        close_client(command)
        error
    end
  end

  defp idle_update(_command, update, _timeout), do: {:ok, update}

  @doc """
  Execute an IMAP command with the client.
  """
  def exec(client, %Request{} = req) do
    with {:ok, command} <- start_command(client, req) do
      receive_response(command, "")
    end
  end

  defp start_command(agent, req) do
    with %Client{} = client <- Agent.get_and_update(agent, &next_tag/1) do
      tag = "EX#{client.tag_number}"

      command = %{
        agent: agent,
        conn: client.conn,
        tag: tag,
        timeout: client.timeout,
        deadline: deadline(client.timeout),
        byte_credit: 0
      }

      with :ok <- imap_send_raw(command, Request.serialize(%{req | tag: tag})) do
        {:ok, command}
      end
    end
  end

  defp next_tag(%{closed: true} = client), do: {{:error, :closed}, client}
  defp next_tag(client), do: {client, %{client | tag_number: client.tag_number + 1}}

  defp receive_response(command, prefix) do
    with {:ok, message} <- imap_receive(command, prefix) do
      message
      |> Parser.response()
      |> Response.extract()
    end
  end

  defp imap_send_raw(command, message) do
    Logger.debug(">>> #{redact(message)}")

    case Socket.send(command.conn, message) do
      :ok ->
        :ok

      {:error, _} = error ->
        close_client(command)
        error
    end
  end

  defp redact(message) do
    Regex.replace(~r/^(\S+ LOGIN \S+) .*$/im, message, "\\1 [REDACTED]")
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: {:ok, :infinity}

  defp remaining(deadline) do
    timeout = deadline - System.monotonic_time(:millisecond)
    if timeout > 0, do: {:ok, timeout}, else: {:error, :timeout}
  end

  defp check_deadline(:infinity), do: :ok

  defp check_deadline(deadline) do
    if System.monotonic_time(:millisecond) <= deadline, do: :ok, else: {:error, :timeout}
  end

  # Data arriving at @min_bytes_per_ms or faster keeps a command alive, never for more than one
  # timeout ahead.
  defp extend_deadline(%{deadline: :infinity} = command, _bytes), do: command

  defp extend_deadline(
         %{deadline: deadline, timeout: timeout, byte_credit: credit} = command,
         bytes
       ) do
    total = credit + bytes
    extended = min(deadline + div(total, @min_bytes_per_ms), deadline(timeout))
    %{command | deadline: max(deadline, extended), byte_credit: rem(total, @min_bytes_per_ms)}
  end

  defp recv(%{conn: conn, deadline: deadline} = command) do
    with {:ok, timeout} <- remaining(deadline),
         {:ok, _} = reply <- Socket.recv(conn, timeout),
         # An adapter may return data late, especially if it only supports recv/2.
         :ok <- check_deadline(deadline) do
      reply
    else
      {:error, _} = error ->
        close_client(command)
        error
    end
  end

  defp close_client(%{conn: conn, agent: agent}) do
    Socket.close(conn)
    # Even without close/1, a late reply must never reach another command.
    if agent, do: mark_closed(agent)
  end

  # The owner may have stopped the agent while this process was waiting for data.
  defp mark_closed(agent) do
    Agent.update(agent, &%{&1 | closed: true})
  catch
    :exit, _ -> :ok
  end

  # Untagged lines may come before the continuation. They are returned with the data after it.
  defp receive_continuation(command, buffer \\ "", untagged \\ []) do
    case receive_line(command, buffer) do
      {:ok, "+" <> _, rest} ->
        {:ok, IO.iodata_to_binary([Enum.reverse(untagged), rest])}

      {:ok, "*" <> _ = line, rest} ->
        with {:ok, response, rest} <- finish_untagged(command, line, rest) do
          receive_continuation(command, rest, [response | untagged])
        end

      {:ok, other, rest} ->
        if String.starts_with?(other, command.tag <> " "),
          do: drain_untagged(command, rest),
          else: close_client(command)

        {:error, other}

      error ->
        error
    end
  end

  # Updates may follow a rejection in the same read. The last one may still be incomplete, and its
  # end must not be left for the next command. Anything else closes the client, as does a failed read.
  defp drain_untagged(_command, ""), do: :ok

  defp drain_untagged(command, "*" <> _ = buffer) do
    with {:ok, line, rest} <- receive_line(command, buffer),
         {:ok, _response, rest} <- finish_untagged(command, line, rest) do
      drain_untagged(command, rest)
    end
  end

  defp drain_untagged(command, _buffer), do: close_client(command)

  defp finish_untagged(command, line, rest, chunks \\ []) do
    chunks = [line | chunks]

    case literal_size(line) do
      nil ->
        {:ok, Enum.reverse(chunks), rest}

      size ->
        with {:ok, literal, rest} <- receive_bytes(command, rest, size),
             {:ok, tail, rest} <- receive_line(command, rest) do
          finish_untagged(command, tail, rest, [literal | chunks])
        end
    end
  end

  # Status responses end in free text, so a `{n}` there does not announce a literal.
  defp literal_size(line) do
    with [_, size] <- Regex.run(~r/\{(\d+)\+?\}\r\n\z/, line),
         false <- Regex.match?(~r/\A\* (OK|NO|BAD|BYE|PREAUTH) /i, line) do
      String.to_integer(size)
    else
      _ -> nil
    end
  end

  defp receive_bytes(command, buffer, count, chunks \\ [])

  defp receive_bytes(_command, buffer, 0, chunks) do
    {:ok, Enum.reverse(chunks), buffer}
  end

  defp receive_bytes(_command, buffer, count, chunks) when byte_size(buffer) >= count do
    {taken, rest} = :erlang.split_binary(buffer, count)
    {:ok, Enum.reverse([taken | chunks]), rest}
  end

  defp receive_bytes(command, buffer, count, chunks) do
    with {:ok, chunk} <- recv(command) do
      receive_bytes(
        command,
        chunk,
        count - byte_size(buffer),
        if(buffer == "", do: chunks, else: [buffer | chunks])
      )
    end
  end

  defp receive_line(command, buffer \\ "", chunks \\ []) do
    case :binary.split(buffer, "\n") do
      [line, rest] ->
        {:ok, IO.iodata_to_binary(Enum.reverse(["\n", line | chunks])), rest}

      [_] ->
        with {:ok, chunk} <- recv(command) do
          receive_line(command, chunk, if(buffer == "", do: chunks, else: [buffer | chunks]))
        end
    end
  end

  defp imap_receive(command, prefix \\ "") do
    assemble_msg(command, prefix, [], %{line: "", skip: 0})
  end

  # The tagged reply is only looked for at the start of a line outside literals: a `{n}` at the
  # end of a line announces n bytes of data, which may hold anything, even a line that starts
  # with the tag.
  defp assemble_msg(command, chunk, chunks, scan) do
    chunks = [chunk | chunks]

    case scan_reply(chunk, command.tag <> " ", scan) do
      :done ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {:more, scan} ->
        with {:ok, next} <- recv(command) do
          Logger.debug("<<<\n#{next}")

          command
          |> extend_deadline(byte_size(next))
          |> assemble_msg(next, chunks, scan)
        end
    end
  end

  defp scan_reply("", _tag_part, scan), do: {:more, scan}

  defp scan_reply(data, tag_part, %{skip: skip} = scan) when skip > 0 do
    taken = min(skip, byte_size(data))
    rest = binary_part(data, taken, byte_size(data) - taken)
    scan_reply(rest, tag_part, %{scan | skip: skip - taken})
  end

  defp scan_reply(data, tag_part, %{line: line} = scan) do
    case :binary.split(data, "\n") do
      [partial] ->
        {:more, %{scan | line: line <> partial}}

      [rest_of_line, rest] ->
        line = line <> rest_of_line <> "\n"

        if String.starts_with?(line, tag_part) do
          :done
        else
          scan_reply(rest, tag_part, %{line: "", skip: literal_size(line) || 0})
        end
    end
  end
end
