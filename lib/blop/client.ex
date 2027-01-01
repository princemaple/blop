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
    buffer: "",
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

    # these errors must not show the options, which hold the password
    host = opts[:host] || raise ArgumentError, "missing the :host option"

    unless match?({_username, _password}, opts[:login]) or is_nil(opts[:login]) do
      raise ArgumentError, "the :login option must be a tuple of username and password"
    end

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
         greeting = %{
           agent: nil,
           conn: conn,
           timeout: timeout,
           deadline: deadline,
           byte_credit: 0,
           buffer: ""
         },
         {:ok, capability, %{buffer: buffer}} <- read_line(greeting),
         {:ok, client} <-
           Agent.start_link(fn ->
             %Client{conn: conn, capability: capability, timeout: timeout, buffer: buffer}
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
         {:ok, raw} <- read_reply(command) do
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
         {:ok, untagged, command} <- read_continuation(command),
         :ok <- imap_send_raw(command, content <> "\r\n") do
      # A slow upload must not use up the time to read the reply: the message may be stored.
      command |> restart_timeout() |> receive_response(untagged)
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
         {:ok, untagged, command} <- read_continuation(command),
         {:ok, command} <- wait_for_update(command, untagged, timeout) do
      command |> restart_timeout() |> finish_idle(untagged)
    end
  end

  # An update may already have arrived with the continuation.
  defp wait_for_update(%{buffer: ""} = command, [], timeout) do
    case Socket.recv(command.conn, timeout) do
      {:ok, update} ->
        {:ok, %{command | buffer: update}}

      {:error, :timeout} when timeout != :infinity ->
        {:ok, command}

      {:error, _} = error ->
        close_client(command)
        error
    end
  end

  defp wait_for_update(command, _untagged, _timeout), do: {:ok, command}

  # What has arrived is read to the end of a response before DONE is sent, because the server may
  # have ended IDLE itself. DONE would then be answered as a command of its own.
  defp finish_idle(%{buffer: ""} = command, untagged) do
    with :ok <- imap_send_raw(command, "DONE\r\n"), do: receive_response(command, untagged)
  end

  defp finish_idle(command, untagged) do
    with {:ok, kind, response, command} <- read_response(command) do
      case kind do
        :tagged -> command |> finish_reply([response | untagged]) |> extract(command.tag)
        _ -> finish_idle(command, [response | untagged])
      end
    end
  end

  @doc """
  Execute an IMAP command with the client.
  """
  def exec(client, %Request{} = req) do
    with {:ok, command} <- start_command(client, req) do
      receive_response(command, [])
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
        byte_credit: 0,
        buffer: client.buffer
      }

      with :ok <- imap_send_raw(command, Request.serialize(%{req | tag: tag})) do
        {:ok, command}
      end
    end
  end

  defp next_tag(%{closed: true} = client), do: {{:error, :closed}, client}

  defp next_tag(client) do
    {client, %{client | tag_number: client.tag_number + 1, buffer: ""}}
  end

  defp receive_response(command, untagged),
    do: command |> read_reply(untagged) |> extract(command.tag)

  defp extract({:error, _} = error, _tag), do: error

  defp extract({:ok, reply}, tag) do
    with {:error, {:parse_error, _, _}} = error <- reply |> Parser.parse() |> Response.extract() do
      # the command was refused, whatever else is in the reply
      case tagged_status(reply, tag) do
        {:error, {status, text}} -> {:error, {status, [text]}}
        _ -> error
      end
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

  defp restart_timeout(command) do
    %{command | deadline: deadline(command.timeout), byte_credit: 0}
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
         {:ok, data} <- Socket.recv(conn, timeout),
         # An adapter may return data late, especially if it only supports recv/2.
         :ok <- check_deadline(deadline) do
      Logger.debug("<<<\n#{data}")
      {:ok, data, extend_deadline(command, byte_size(data))}
    else
      {:error, _} = error ->
        close_client(command)
        error
    end
  end

  defp close_client(%{conn: conn, agent: agent}) do
    Socket.close(conn)
    # Even without close/1, a late reply must never reach another command.
    update_client(agent, &%{&1 | closed: true})
  end

  defp update_client(nil, _fun), do: :ok

  # The owner may have stopped the agent while this process was waiting for data.
  defp update_client(agent, fun) do
    Agent.update(agent, fun)
  catch
    :exit, _ -> :ok
  end

  # The functions below read from `command.buffer`, which holds what has arrived and is not used
  # yet, and return the command with what is left. Responses are collected newest first.

  # Untagged responses may come before the continuation. They belong to the reply.
  defp read_continuation(command, untagged \\ []) do
    with {:ok, kind, response, command} <- read_response(command) do
      case kind do
        :untagged ->
          read_continuation(command, [response | untagged])

        :continuation ->
          {:ok, untagged, command}

        :tagged ->
          keep_buffer(command)
          {:error, IO.iodata_to_binary(response)}

        :unknown ->
          close_client(command)
          {:error, IO.iodata_to_binary(response)}
      end
    end
  end

  # The whole reply to a command as it was sent, up to the tagged line.
  defp read_reply(command, responses \\ []) do
    with {:ok, kind, response, command} <- read_response(command) do
      case kind do
        :tagged -> finish_reply(command, [response | responses])
        _ -> read_reply(command, [response | responses])
      end
    end
  end

  defp finish_reply(command, responses) do
    keep_buffer(command)
    {:ok, responses |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  # An update can follow the tagged line in the same read. It is kept for the next command.
  # Anything else means that the replies no longer match the commands.
  defp keep_buffer(%{buffer: ""}), do: :ok

  defp keep_buffer(%{buffer: buffer} = command) do
    if String.starts_with?(buffer, ["*", "D"]),
      do: update_client(command.agent, &%{&1 | buffer: buffer}),
      else: close_client(command)
  end

  defp read_response(command) do
    with {:ok, line, command} <- read_line(command) do
      cond do
        String.starts_with?(line, command.tag <> " ") ->
          {:ok, :tagged, line, command}

        String.starts_with?(line, "+") ->
          {:ok, :continuation, line, command}

        # The server had ended IDLE just before it got our DONE, and refuses it.
        String.starts_with?(line, "DONE ") ->
          read_response(command)

        true ->
          kind = if String.starts_with?(line, "*"), do: :untagged, else: :unknown

          with {:ok, response, command} <- read_literals(command, line) do
            {:ok, kind, response, command}
          end
      end
    end
  end

  # A `{n}` at the end of a line announces n bytes of data, which may hold anything, even a line
  # that starts with the tag. The response goes on after them.
  defp read_literals(command, line, chunks \\ []) do
    chunks = [line | chunks]

    case literal_size(line) do
      nil ->
        {:ok, Enum.reverse(chunks), command}

      size ->
        with {:ok, literal, command} <- read_bytes(command, size),
             {:ok, line, command} <- read_line(command) do
          read_literals(command, line, [literal | chunks])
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

  defp read_line(%{buffer: buffer} = command, chunks \\ []) do
    case :binary.split(buffer, "\n") do
      [line, rest] ->
        {:ok, IO.iodata_to_binary([Enum.reverse(chunks), line, "\n"]), %{command | buffer: rest}}

      [_] ->
        with {:ok, data, command} <- recv(command) do
          read_line(%{command | buffer: data}, [buffer | chunks])
        end
    end
  end

  defp read_bytes(command, count, chunks \\ [])

  defp read_bytes(%{buffer: buffer} = command, count, chunks) when byte_size(buffer) >= count do
    {bytes, rest} = :erlang.split_binary(buffer, count)
    {:ok, Enum.reverse([bytes | chunks]), %{command | buffer: rest}}
  end

  defp read_bytes(%{buffer: buffer} = command, count, chunks) do
    with {:ok, data, command} <- recv(command) do
      read_bytes(%{command | buffer: data}, count - byte_size(buffer), [buffer | chunks])
    end
  end
end
