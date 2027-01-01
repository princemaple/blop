defmodule Blop.Watcher do
  @moduledoc """
  Watches a mailbox with IDLE and sends a message when it changes.

  It has its own connection, logs in again when that is lost, and waits longer after each failure.
  Put it under a supervisor:

      children = [
        {Blop.Watcher,
         client: [host: "imap.my.host", login: {"me@my.host", "my_strong_password"}],
         mailbox: "INBOX",
         notify: MyApp.Mail}
      ]

  The process given as `:notify` then receives `{:blop, event, mailbox_name, data}`:

  - `{:blop, :connected, "INBOX", %Blop.Mailbox{}}` - watching has started. This comes again after
    every reconnection. Mail may have arrived in between, so compare `:exists` or fetch.
  - `{:blop, :updated, "INBOX", updates}` - something changed. `updates` has `{"EXISTS", count}`,
    `{"RECENT", count}`, `{"EXPUNGE", sequence}` and, for changed messages, lists such as
    `[flags: flags]`. It is empty when the server sent something Blop cannot read.
  - `{:blop, :disconnected, "INBOX", reason}` - the connection was lost or could not be made. It
    is tried again, and this is sent for every failure.

  The watcher does not fetch mail. Do that with a `Blop.Client` of your own, which is not blocked
  by IDLE.

  Options:

  - `:client` - The options for `Blop.Client.new/1`, with `:login`, or a function that returns
    them. It is called for every connection. Prefer a function in a supervisor, which
    writes the arguments of a child that crashes to the log, including a password. (required)
  - `:notify` - A pid or a registered name. Nothing is sent while the name is not registered.
    (required)
  - `:mailbox` - The mailbox to watch, "INBOX" by default. Start one watcher for each mailbox, and
    give them different ids with `Supervisor.child_spec/2`.
  - `:idle_timeout` - Milliseconds before IDLE is renewed when nothing happens. This keeps servers
    and routers from dropping the connection and notices one that is dead. Default is 300_000.
  - `:min_backoff` and `:max_backoff` - Milliseconds to wait after the first failure, doubled for
    each one that follows, and the longest wait. Defaults are 1_000 and 300_000. When the server
    refuses the login or the mailbox, the longest wait is used at once.
  """
  use Task, restart: :permanent

  alias Blop.{Client, Mailbox, Request, Socket}

  @defaults [
    mailbox: "INBOX",
    idle_timeout: 300_000,
    min_backoff: 1_000,
    max_backoff: 300_000
  ]

  # an idle that ends sooner without news is not repeated at once
  @min_idle 1_000

  @doc """
  Start a watcher linked to the calling process. See the module docs for the options.
  """
  @spec start_link(keyword) :: {:ok, pid}
  def start_link(opts) do
    # the errors name only the keys, since the options may hold a password
    opts =
      case Keyword.validate(opts, [:client, :notify | @defaults]) do
        {:ok, opts} -> opts
        {:error, keys} -> raise ArgumentError, "unknown options of Blop.Watcher: #{inspect(keys)}"
      end

    for key <- [:client, :notify], !opts[key] do
      raise ArgumentError, "missing the #{inspect(key)} option of Blop.Watcher"
    end

    state = Map.new(opts)
    # a closure, so that a crash report does not show the password as an argument
    Task.start_link(fn -> run(state, 0) end)
  end

  defp run(state, failures) do
    {reason, worked?} = connect(state)
    notify(state, :disconnected, reason)

    failures = if worked?, do: 0, else: failures
    Process.sleep(backoff(state, reason, failures))
    run(state, failures + 1)
  end

  defp backoff(%{min_backoff: min, max_backoff: max}, reason, failures) do
    if refused?(reason), do: max, else: min(min * Integer.pow(2, min(failures, 20)), max)
  end

  # asking again soon does not help, and may get the account locked
  defp refused?({status, _text}) when status in ["NO", "BAD"], do: true
  defp refused?(reason), do: is_binary(reason)

  # Returns why the connection ended, and whether an IDLE had succeeded on it.
  defp connect(state) do
    case Client.new(client_options(state.client)) do
      {:ok, client} ->
        result = watch(client, state)
        close(client)
        result

      {:error, reason} ->
        {reason, false}
    end
  end

  defp client_options(fun) when is_function(fun, 0), do: fun.()
  defp client_options(opts), do: opts

  # Not Client.examine/2, which needs the whole list of mailboxes first. EXAMINE is a SELECT that
  # does not change anything in the mailbox.
  defp watch(client, state) do
    case Client.exec(client, Request.examine(inspect(state.mailbox))) do
      {:ok, replies} ->
        counts = for {name, count} when is_integer(count) <- replies, into: %{}, do: {name, count}

        notify(state, :connected, %Mailbox{
          name: state.mailbox,
          exists: counts["EXISTS"],
          recent: counts["RECENT"]
        })

        idle(client, state, false)

      {:error, reason} ->
        {reason, false}
    end
  end

  defp idle(client, state, worked?) do
    started = System.monotonic_time(:millisecond)

    case Client.idle(client, state.idle_timeout) do
      {:ok, replies} ->
        case Enum.filter(replies, &update?/1) do
          [] -> Process.sleep(max(started + min_idle(state) - now(), 0))
          updates -> notify(state, :updated, updates)
        end

        idle(client, state, true)

      # the reply was read to its end, so the connection is still good
      {:error, {:parse_error, _reason, _rest}} ->
        notify(state, :updated, [])
        idle(client, state, true)

      {:error, reason} ->
        {reason, worked?}
    end
  end

  defp min_idle(state), do: min(@min_idle, state.idle_timeout)
  defp now, do: System.monotonic_time(:millisecond)

  # Servers also send texts such as "* OK Still here" to keep the connection open.
  defp update?({name, count}) when is_binary(name) and is_integer(count), do: true
  defp update?([{name, _value} | _]) when is_atom(name), do: true
  defp update?(_reply), do: false

  defp notify(state, event, data) do
    if target = GenServer.whereis(state.notify) do
      send(target, {:blop, event, state.mailbox, data})
    end
  end

  defp close(client) do
    unless Client.info(client, :closed), do: Socket.close(Client.info(client, :conn))
    Agent.stop(client)
  end
end
