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
    case assemble_msg(conn, req.tag, timeout, [], "") do
      {:ok, _} = ok ->
        ok

      {:error, _} = error ->
        # a late reply would be read as the answer to the next command
        Socket.close(conn)
        error
    end
  end

  # Only the unfinished last line can start the tagged reply, so each chunk is
  # checked together with that line instead of with everything received so far.
  defp assemble_msg(conn, tag, timeout, chunks, tail) do
    with {:ok, chunk} <- Socket.recv(conn, timeout) do
      Logger.debug("<<<\n#{chunk}")

      chunks = [chunk | chunks]
      window = tail <> chunk

      if complete?(window, tag) do
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
      else
        assemble_msg(conn, tag, timeout, chunks, last_line(window))
      end
    end
  end

  defp last_line(data) do
    case :binary.matches(data, "\n") do
      [] ->
        data

      matches ->
        {pos, _} = List.last(matches)
        binary_part(data, pos + 1, byte_size(data) - pos - 1)
    end
  end

  defp complete?(message, tag) do
    tag_part = tag <> " "

    :binary.matches(message, tag_part)
    |> Enum.any?(fn {pos, len} ->
      # Check if it's start of line
      is_start = pos == 0 or :binary.at(message, pos - 1) == 10

      if is_start do
        # Check if line is terminated
        match?(
          {_, _},
          :binary.match(message, "\r\n", scope: {pos + len, byte_size(message) - (pos + len)})
        )
      else
        false
      end
    end)
  end
end
