defmodule Blop.Client do
  alias Blop.{Parser, Request, Response, Socket, Client, Mailbox}

  require Logger

  defstruct [
    :conn,
    :capability,
    selected_mailbox: nil,
    mailboxes: [],
    logged_in: false,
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
  - `:timeout` - Milliseconds to wait for the server when connecting and for each reply.
    Default is 30_000. Pass `:infinity` to wait forever.

  Returns `{:ok, client}`, or `{:error, reason}` when the connection, the greeting or the
  automatic login fails. After a timeout or a closed connection the socket is closed and
  further commands return `{:error, :closed}`.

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

    with {:ok, conn} <- Socket.connect(socket_module, to_charlist(host), port, conn_opts, timeout),
         conn = {socket_module, conn},
         {:ok, capability} <- receive_greeting(conn, timeout),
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
              Socket.close(conn)
              Agent.stop(client)
              {:error, reason}
          end

        nil ->
          {:ok, client}
      end
    else
      {:error, reason} ->
        Logger.error("Failed to create IMAP client: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp receive_greeting(conn, timeout) do
    case Socket.recv(conn, timeout) do
      {:ok, message} ->
        {:ok, message}

      {:error, reason} ->
        Socket.close(conn)
        {:error, reason}
    end
  end

  @doc """
  Log the client in to the server with the given username and password.
  """
  def login(client, username, password) do
    with {:ok, _} <- Client.exec(client, Request.login(username, password)) do
      Agent.update(client, &Map.put(&1, :logged_in, true))
    else
      {:error, reason} ->
        Logger.error("Failed to log in: #{inspect(reason)}")
        {:error, reason}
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
    with true <- Agent.get(client, & &1.logged_in),
         {:ok, list} <- Client.exec(client, Request.list(reference, mailbox)) do
      for {:mailbox, name, delimiter, flags} <- list do
        %Blop.Mailbox{name: name, delimiter: delimiter, flags: flags}
      end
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
    with true <- Agent.get(client, & &1.logged_in),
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
    with true <- Agent.get(client, & &1.logged_in),
         {:ok, _resp} <- Client.exec(client, Request.create(inspect(mailbox))) do
      :ok
    end
  end

  @doc """
  Perform a FETCH command on the server to get a list of messages.
  """
  @spec fetch(pid()) :: [Mail.Message.t()]
  def fetch(client) do
    do_fetch(
      client,
      Request.fetch(Request.sequence_set(__MODULE__.info(client, :selected_mailbox).exists))
    )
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
    with true <- Agent.get(client, & &1.logged_in),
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
  defp exec_raw(client_agent, %Request{} = req) do
    with true <- Agent.get(client_agent, & &1.logged_in) || {:error, :not_logged_in} do
      client =
        Agent.get_and_update(
          client_agent,
          &{&1, %{&1 | tag_number: &1.tag_number + 1}}
        )

      req = %{req | tag: "EX#{client.tag_number}"}

      imap_send(client, req)

      with {:ok, raw} <- imap_receive(client, req) do
        tagged_status(raw, req.tag)
      end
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

    with true <- Agent.get(client, & &1.logged_in) do
      do_append(client, Request.append(params), content)
    end
  end

  defp do_append(client_agent, %Request{} = req, content) do
    client =
      Agent.get_and_update(
        client_agent,
        &{&1, %{&1 | tag_number: &1.tag_number + 1}}
      )

    req = %{req | tag: "EX#{client.tag_number}"}

    # 1. Send command
    imap_send(client, req)

    # 2. Receive continuation or error
    case Socket.recv(client.conn, client.timeout) do
      {:ok, "+" <> _} ->
        # 3. Send content
        imap_send_raw(client.conn, content <> "\r\n")

        # 4. Receive final response
        receive_response(client, req)

      {:ok, other} ->
        # Could be an error or unexpected response
        Logger.error("Unexpected response during APPEND: #{inspect(other)}")
        {:error, other}

      {:error, _} = error ->
        Socket.close(client.conn)
        error
    end
  end

  @doc """
  Enter IDLE state and wait for an update.
  """
  def idle(client) do
    with true <- Agent.get(client, & &1.logged_in) do
      do_idle(client)
    end
  end

  defp do_idle(client_agent) do
    client =
      Agent.get_and_update(
        client_agent,
        &{&1, %{&1 | tag_number: &1.tag_number + 1}}
      )

    req = %Request{tag: "EX#{client.tag_number}", command: "IDLE", params: []}

    # 1. Send IDLE
    imap_send(client, req)

    # 2. Receive continuation
    case Socket.recv(client.conn, client.timeout) do
      {:ok, "+" <> _} ->
        # 3. Wait for update (blocking, an idle connection can be quiet for long)
        with {:ok, update_data} <- Socket.recv(client.conn, :infinity) do
          # 4. Send DONE
          imap_send_raw(client.conn, "DONE\r\n")

          # 5. Receive final tagged response
          with {:ok, tag_resp} <- imap_receive(client, req) do
            # 6. Combine and parse
            (update_data <> tag_resp)
            |> Parser.response()
            |> Response.extract()
          end
        else
          {:error, _} = error ->
            Socket.close(client.conn)
            error
        end

      {:ok, other} ->
        Logger.error("Unexpected response during IDLE: #{inspect(other)}")
        {:error, other}

      {:error, _} = error ->
        Socket.close(client.conn)
        error
    end
  end

  @doc """
  Execute an IMAP command with the client.
  """
  def exec(client_agent, %Request{} = req) do
    client =
      Agent.get_and_update(
        client_agent,
        &{&1, %{&1 | tag_number: &1.tag_number + 1}}
      )

    req = %{req | tag: "EX#{client.tag_number}"}

    imap_send(client, req)

    receive_response(client, req)
  end

  defp receive_response(client, req) do
    with {:ok, message} <- imap_receive(client, req) do
      message
      |> Parser.response()
      |> Response.extract()
    end
  end

  defp imap_send(%{conn: conn}, req) do
    message = Request.serialize(req)
    imap_send_raw(conn, message)
  end

  defp imap_send_raw(conn, message) do
    Logger.debug(">>> #{redact(message)}")
    Socket.send(conn, message)
  end

  defp redact(message) do
    Regex.replace(~r/^(\S+ LOGIN \S+) .*$/im, message, "\\1 [REDACTED]")
  end

  defp imap_receive(%{conn: conn, timeout: timeout}, req) do
    case assemble_msg(conn, req.tag, timeout, [], %{line: "", skip: 0}) do
      {:ok, _} = ok ->
        ok

      {:error, _} = error ->
        # a late reply would be read as the answer to the next command
        Socket.close(conn)
        error
    end
  end

  # The tagged reply is only looked for at the start of a line outside literals: a `{n}` at the
  # end of a line announces n bytes of data, which may hold anything, even a line that starts
  # with the tag.
  defp assemble_msg(conn, tag, timeout, chunks, scan) do
    with {:ok, chunk} <- Socket.recv(conn, timeout) do
      Logger.debug("<<<\n#{chunk}")

      chunks = [chunk | chunks]

      case scan_reply(chunk, tag <> " ", scan) do
        :done -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
        {:more, scan} -> assemble_msg(conn, tag, timeout, chunks, scan)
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

        cond do
          String.starts_with?(line, tag_part) ->
            :done

          match = Regex.run(~r/\{(\d+)\+?\}\r\n\z/, line) ->
            scan_reply(rest, tag_part, %{line: "", skip: String.to_integer(Enum.at(match, 1))})

          true ->
            scan_reply(rest, tag_part, %{line: "", skip: 0})
        end
    end
  end
end
