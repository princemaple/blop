defmodule Preview.Session do
  @moduledoc """
  The one IMAP connection of the preview, shared by every tab and kept over page reloads.

  A Blop client handles one command at a time, so all calls go through this process. To try a new
  `Blop.Client` function, call it by name; the call, its time and its result show up in the page:

      Preview.Session.run(fn blop ->
        blop.(:select, ["INBOX"])
        blop.(:my_new_function, [1, 2])
      end)
  """
  use GenServer

  alias Blop.Client

  @topic "session"
  @log_size 50
  @disconnected %{client: nil, account: nil, folders: [], watcher: nil, watching: nil}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Preview.PubSub, @topic)

  def info, do: GenServer.call(__MODULE__, :info, :infinity)

  @doc "Connect with `%{host:, port:, tls:, username:, password:}`, replacing the current connection."
  def connect(account), do: GenServer.call(__MODULE__, {:connect, account}, :infinity)

  def disconnect, do: GenServer.call(__MODULE__, :disconnect, :infinity)

  @doc "List the folders again, after creating some."
  def refresh, do: GenServer.call(__MODULE__, :refresh, :infinity)

  @doc "Run `fun` with a function that calls `Blop.Client`; nothing else uses the client meanwhile."
  def run(fun), do: GenServer.call(__MODULE__, {:run, fun}, :infinity)

  @doc "Wait for updates of a folder with IDLE, on a second connection. `nil` stops."
  def watch(folder), do: GenServer.call(__MODULE__, {:watch, folder}, :infinity)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, Map.put(@disconnected, :log, [])}
  end

  @impl true
  def handle_call(:info, _from, state), do: {:reply, public(state), state}

  def handle_call({:connect, account}, _from, state) do
    state = drop(state)

    case open(account) do
      {:ok, client} ->
        state = refresh_folders(%{state | client: client, account: account})
        {:reply, :ok, broadcast(state)}

      error ->
        {:reply, error, broadcast(state)}
    end
  end

  def handle_call(:disconnect, _from, state), do: {:reply, :ok, state |> drop() |> broadcast()}

  def handle_call(_request, _from, %{client: nil} = state) do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call(:refresh, _from, state) do
    {:reply, :ok, state |> refresh_folders() |> broadcast()}
  end

  def handle_call({:run, fun}, _from, %{client: client} = state) do
    reply = safely(fn -> fun.(fn name, args -> call(client, name, args) end) end)

    # the client refuses further commands after a receive error
    if Client.info(client, :closed) do
      with {:error, reason} <- reply do
        Phoenix.PubSub.broadcast(Preview.PubSub, @topic, {:lost, reason})
      end

      {:reply, reply, state |> drop() |> broadcast()}
    else
      {:reply, reply, state}
    end
  end

  def handle_call({:watch, folder}, _from, state) do
    state = stop_watcher(state)
    account = state.account
    watcher = if folder, do: spawn_link(fn -> watch_loop(account, folder) end)
    {:reply, :ok, broadcast(%{state | watcher: watcher, watching: folder})}
  end

  @impl true
  def handle_info({:log, entry}, state) do
    {:noreply, broadcast(%{state | log: Enum.take([entry | state.log], @log_size)})}
  end

  def handle_info({:EXIT, pid, _reason}, %{watcher: pid} = state) when is_pid(pid) do
    {:noreply, broadcast(%{state | watcher: nil, watching: nil})}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: drop(state)

  defp public(state),
    do: Map.take(state, [:folders, :watching, :log]) |> Map.put(:account, name(state.account))

  defp name(nil), do: nil
  defp name(%{label: label}), do: label
  defp name(account), do: "#{account.username} @ #{account.host}"

  defp broadcast(state) do
    Phoenix.PubSub.broadcast(Preview.PubSub, @topic, {:session, public(state)})
    state
  end

  defp open(account) do
    timed("Client.new(host: #{inspect(account.host)}, port: #{account.port}, …)", fn ->
      Client.new(options(account))
    end)
  end

  defp options(%{host: host} = account) do
    transport =
      if account.tls do
        [
          ssl: [
            verify: :verify_peer,
            server_name_indication: to_charlist(host),
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ]
        ]
      else
        [socket_module: :gen_tcp, gen_tcp: [:binary, active: false]]
      end

    [host: host, port: account.port, login: {account.username, account.password}] ++ transport
  end

  defp refresh_folders(state) do
    case call(state.client, :list, []) do
      folders when is_list(folders) -> %{state | folders: folders}
      _ -> state
    end
  end

  defp drop(%{client: nil} = state), do: stop_watcher(state)

  defp drop(%{client: client} = state) do
    unless Client.info(client, :closed) do
      conn = Client.info(client, :conn)
      call(client, :exec, [Blop.Request.logout()])
      Blop.Socket.close(conn)
    end

    Agent.stop(client)
    state |> stop_watcher() |> Map.merge(@disconnected)
  end

  defp stop_watcher(%{watcher: nil} = state), do: state

  defp stop_watcher(%{watcher: pid} = state) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    %{state | watcher: nil, watching: nil}
  end

  defp watch_loop(account, folder) do
    with {:ok, client} <- open(account),
         [_ | _] <- call(client, :list, []),
         %Blop.Mailbox{} <- call(client, :select, [folder]) do
      idle_loop(client, folder)
    end
  end

  defp idle_loop(client, folder) do
    with {:ok, _updates} <- call(client, :idle, []) do
      Phoenix.PubSub.broadcast(Preview.PubSub, @topic, {:updated, folder})
      idle_loop(client, folder)
    end
  end

  defp call(client, name, args) do
    label = "Client.#{name}(#{Enum.map_join(args, ", ", &short(&1, 120))})"
    timed(label, fn -> apply(Client, name, [client | args]) end)
  end

  defp timed(label, fun) do
    started = System.monotonic_time(:microsecond)
    result = safely(fun)
    ms = (System.monotonic_time(:microsecond) - started) / 1000

    entry = %{
      id: System.unique_integer([:positive]),
      at: Time.truncate(Time.utc_now(), :second),
      call: label,
      ms: Float.round(ms, 1),
      ok?: not match?({:error, _}, result) and result != false,
      result: short(result, 2_000)
    }

    send(__MODULE__, {:log, entry})
    result
  end

  # A crash in the code under development should be shown, not take the connection down.
  defp safely(fun) do
    fun.()
  rescue
    error -> {:error, Exception.format(:error, error, Enum.take(__STACKTRACE__, 5))}
  catch
    kind, reason -> {:error, Exception.format(kind, reason)}
  end

  # inspect/2 shows bytes that are not UTF-8 as <<...>>, so the text is always safe to send
  defp short(term, max) do
    text = inspect(term, limit: 50, printable_limit: 300)
    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end
end
