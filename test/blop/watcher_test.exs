defmodule Blop.WatcherTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Blop.{Mailbox, Watcher}

  # A server whose connections are driven by the test. Each line a client sends arrives as
  # {:line, socket, line}, each connection as {:accepted, socket}.
  defp server do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :line, active: false])
    {:ok, port} = :inet.port(listener)
    spawn_link(fn -> accept(listener, test) end)
    port
  end

  defp accept(listener, test) do
    {:ok, socket} = :gen_tcp.accept(listener)
    send(test, {:accepted, socket})
    :gen_tcp.send(socket, "* OK ready\r\n")
    pid = spawn(fn -> read(socket, test) end)
    :gen_tcp.controlling_process(socket, pid)
    accept(listener, test)
  end

  defp read(socket, test) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, line} ->
        send(test, {:line, socket, line})
        read(socket, test)

      {:error, reason} ->
        send(test, {:gone, socket, reason})
    end
  end

  defp client_options(port) do
    [
      host: "localhost",
      port: port,
      socket_module: :gen_tcp,
      gen_tcp: [:binary, active: false],
      login: {"user", "s3cret"},
      timeout: 2_000
    ]
  end

  defp watch(port, opts \\ []) do
    defaults = [client: client_options(port), notify: self(), min_backoff: 10, max_backoff: 20]
    start_supervised!({Watcher, Keyword.merge(defaults, opts)})
  end

  # Wait for a command and answer it. The reply function gets the tag.
  defp answer(command, reply) do
    assert_receive {:line, socket, line}, 2_000
    [tag, rest] = String.split(line, " ", parts: 2)
    assert String.starts_with?(rest, command), "expected #{command}, got #{line}"
    :gen_tcp.send(socket, reply.(tag))
    {socket, tag}
  end

  defp log_in do
    answer("LOGIN", &"#{&1} OK done\r\n")
    answer("EXAMINE \"INBOX\"", &"* 3 EXISTS\r\n* 1 RECENT\r\n#{&1} OK done\r\n")
  end

  defp idling, do: answer("IDLE", fn _ -> "+ idling\r\n" end)

  defp update({socket, tag}, data) do
    :gen_tcp.send(socket, data)
    assert_receive {:line, ^socket, "DONE\r\n"}, 2_000
    :gen_tcp.send(socket, "#{tag} OK done\r\n")
  end

  test "reports the mailbox and then its updates" do
    watch(server())
    log_in()
    assert_receive {:blop, :connected, "INBOX", %Mailbox{name: "INBOX", exists: 3, recent: 1}}

    update(idling(), "* 4 EXISTS\r\n* 2 RECENT\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}, {"RECENT", 2}]}

    update(idling(), "* 2 EXPUNGE\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXPUNGE", 2}]}

    update(idling(), "* 3 FETCH (UID 7 FLAGS (\\Seen))\r\n")
    assert_receive {:blop, :updated, "INBOX", [[{:uid, 7}, {:flags, _}]]}
    refute_received {:blop, _, _, _}
  end

  test "texts that keep the connection open are not reported" do
    watch(server())
    log_in()
    assert_receive {:blop, :connected, _, _}
    update(idling(), "* OK Still here\r\n")
    update(idling(), "* 4 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}]}
    refute_received {:blop, _, _, _}
  end

  test "an update that cannot be read is reported without details" do
    watch(server())
    log_in()
    update(idling(), "* VANISHED 1:3\r\n")
    assert_receive {:blop, :updated, "INBOX", []}
    idling()
    refute_received {:blop, :disconnected, _, _}
  end

  test "connects again when the connection is lost" do
    watch(server())
    log_in()
    assert_receive {:blop, :connected, _, _}
    {socket, _tag} = idling()
    :gen_tcp.shutdown(socket, :read_write)
    assert_receive {:blop, :disconnected, "INBOX", :closed}

    log_in()
    assert_receive {:blop, :connected, "INBOX", %Mailbox{exists: 3}}
    update(idling(), "* 5 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 5}]}
  end

  test "waits longer after each failure, and the longest when the server refuses" do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, closed_port} = :inet.port(listener)
    :gen_tcp.close(listener)

    watch(closed_port, min_backoff: 40, max_backoff: 10_000)

    times =
      for _ <- 1..4 do
        assert_receive {:blop, :disconnected, "INBOX", :econnrefused}, 2_000
        System.monotonic_time(:millisecond)
      end

    [first, second, third] = Enum.zip_with(tl(times), times, &(&1 - &2))
    assert first >= 35 and second >= 75 and third >= 155
    stop_supervised!(Watcher)

    watch(server(), min_backoff: 1, max_backoff: 10_000)
    answer("LOGIN", &"#{&1} NO wrong password\r\n")
    assert_receive {:blop, :disconnected, "INBOX", {"NO", ["wrong password"]}}
    assert_receive {:accepted, _}
    refute_receive {:accepted, _}, 200
  end

  test "a missing mailbox is refused" do
    watch(server(), mailbox: "Nope", max_backoff: 10_000)
    answer("LOGIN", &"#{&1} OK done\r\n")
    answer("EXAMINE \"Nope\"", &"#{&1} NO no such mailbox\r\n")
    assert_receive {:blop, :disconnected, "Nope", {"NO", ["no such mailbox"]}}
    refute_received {:blop, :connected, _, _}
  end

  test "renews IDLE quietly, and notices a dead connection that way" do
    client = server() |> client_options() |> Keyword.put(:timeout, 100)
    watch(0, client: client, idle_timeout: 50)
    log_in()
    assert_receive {:blop, :connected, _, _}
    update(idling(), "")
    {socket, _tag} = idling()
    refute_received {:blop, _, _, _}

    assert_receive {:line, ^socket, "DONE\r\n"}
    # no answer any more
    assert_receive {:blop, :disconnected, "INBOX", :timeout}, 1_000
    log_in()
  end

  test "a function is asked for the client options each time" do
    test = self()
    options = client_options(server())

    watch(0,
      client: fn ->
        send(test, :asked)
        options
      end
    )

    assert_receive :asked
    log_in()
    {socket, _tag} = idling()
    :gen_tcp.shutdown(socket, :read_write)
    assert_receive :asked
  end

  test "sends to a registered name, and goes on while there is none" do
    name = :"watcher_#{System.unique_integer([:positive])}"
    watch(server(), notify: name)
    log_in()
    socket_and_tag = idling()
    Process.register(self(), name)
    update(socket_and_tag, "* 4 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}]}
  end

  test "stops at once with its supervisor and closes the connection" do
    watch(server())
    log_in()
    {socket, _tag} = idling()
    stop_supervised!(Watcher)
    assert_receive {:gone, ^socket, :closed}
  end

  test "the password is not shown when options are wrong or the watcher crashes" do
    client = [login: {"user", "s3cret"}]

    for opts <- [[client: client], [client: client, notify: self(), nope: 1]] do
      error = assert_raise ArgumentError, fn -> Watcher.start_link(opts) end
      refute Exception.message(error) =~ "s3cret"
    end

    Process.flag(:trap_exit, true)

    log =
      capture_log(fn ->
        {:ok, pid} =
          Watcher.start_link(client: client_options(server()), notify: {:bad, :name, :given})

        log_in()
        assert_receive {:EXIT, ^pid, _}, 1_000
        Process.sleep(50)
      end)

    assert log =~ "terminating"
    refute log =~ "s3cret"
  end

  test "the password is not shown when the client options are wrong" do
    Process.flag(:trap_exit, true)

    for client <- [
          [hots: "x", login: {"user", "s3cret"}],
          fn -> [hots: "x", login: {"user", "s3cret"}] end,
          [host: "localhost", login: "user:s3cret"]
        ] do
      log =
        capture_log(fn ->
          {:ok, pid} = Watcher.start_link(client: client, notify: self())
          assert_receive {:EXIT, ^pid, _}, 1_000
          Process.sleep(50)
        end)

      assert log =~ "terminating"
      refute log =~ "s3cret"
    end
  end

  test "an update right behind the final reply of IDLE is reported next" do
    watch(server())
    log_in()
    assert_receive {:blop, :connected, _, _}

    {socket, tag} = idling()
    :gen_tcp.send(socket, "* 4 EXISTS\r\n")
    assert_receive {:line, ^socket, "DONE\r\n"}, 2_000
    :gen_tcp.send(socket, "#{tag} OK done\r\n* 5 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}]}

    {^socket, tag} = idling()
    assert_receive {:line, ^socket, "DONE\r\n"}, 2_000
    :gen_tcp.send(socket, "#{tag} OK done\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 5}]}, 2_000
    refute_received {:blop, :disconnected, _, _}
  end

  test "a server that drops quiet connections does not make the wait grow" do
    watch(server(), min_backoff: 20, max_backoff: 10_000)

    waits =
      for _ <- 1..5 do
        log_in()
        {socket, _tag} = idling()
        Process.sleep(250)
        :gen_tcp.shutdown(socket, :read_write)
        assert_receive {:blop, :disconnected, "INBOX", :closed}
        flush_accepted()
        started = System.monotonic_time(:millisecond)
        assert_receive {:accepted, _}, 2_000
        System.monotonic_time(:millisecond) - started
      end

    assert Enum.max(waits) < 150
  end

  test "a server that drops connections at once does make the wait grow" do
    watch(server(), min_backoff: 20, max_backoff: 10_000)

    waits =
      for _ <- 1..5 do
        log_in()
        {socket, _tag} = idling()
        :gen_tcp.shutdown(socket, :read_write)
        assert_receive {:blop, :disconnected, "INBOX", :closed}
        flush_accepted()
        started = System.monotonic_time(:millisecond)
        assert_receive {:accepted, _}, 2_000
        System.monotonic_time(:millisecond) - started
      end

    assert List.last(waits) > 250
  end

  defp flush_accepted do
    receive do
      {:accepted, _} -> flush_accepted()
    after
      0 -> :ok
    end
  end

  test "a server that always has something to say does not cause a flood" do
    for text <- ["* VANISHED 1:3\r\n", "* 4 EXISTS\r\n"] do
      watch(server())
      log_in()
      assert_receive {:blop, :connected, _, _}
      update(idling(), text)
      assert_receive {:blop, :updated, "INBOX", _}
      refute_receive {:line, _, _}, 500
      stop_supervised!(Watcher)
    end
  end

  test "a mailbox is watched when the reply to EXAMINE cannot be read" do
    watch(server())
    answer("LOGIN", &"#{&1} OK done\r\n")
    answer("EXAMINE", &"* 3 EXISTS\r\n* UNHEARD OF\r\n#{&1} OK done\r\n")
    assert_receive {:blop, :connected, "INBOX", %Mailbox{name: "INBOX", exists: nil}}
    update(idling(), "* 4 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}]}
  end

  test "a refusal that cannot be read is still a refusal" do
    for refused <- ["LOGIN", "EXAMINE"] do
      watch(server(), min_backoff: 1, max_backoff: 10_000)
      if refused == "EXAMINE", do: answer("LOGIN", &"#{&1} OK done\r\n")
      answer(refused, &"* UNHEARD OF\r\n#{&1} NO done\r\n")
      assert_receive {:blop, :disconnected, "INBOX", {:parse_error, _, _}}
      assert_receive {:accepted, _}
      refute_receive {:accepted, _}, 200
      refute_received {:blop, :connected, _, _}
      stop_supervised!(Watcher)
    end
  end

  test "IDLE that the server ends while it is renewed does no harm" do
    watch(server(), idle_timeout: 50)
    log_in()
    assert_receive {:blop, :connected, _, _}
    {socket, tag} = idling()
    assert_receive {:line, ^socket, "DONE\r\n"}, 2_000
    # the server had ended IDLE before it saw DONE, which it then refuses
    :gen_tcp.send(socket, "#{tag} OK idle ended\r\n")
    Process.sleep(20)
    :gen_tcp.send(socket, "DONE BAD unknown command\r\n")

    update(idling(), "* 4 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}]}
    refute_received {:blop, :disconnected, _, _}
  end

  test "texts in other languages are no obstacle" do
    watch(server(), max_backoff: 10_000)
    answer("LOGIN", &"#{&1} OK 登录成功\r\n")
    answer("EXAMINE", &"* 3 EXISTS\r\n#{&1} OK \xE9t\xE9\r\n")
    assert_receive {:blop, :connected, "INBOX", %Mailbox{exists: 3}}
    update(idling(), "* OK 仍在\r\n")
    update(idling(), "* 4 EXISTS\r\n")
    assert_receive {:blop, :updated, "INBOX", [{"EXISTS", 4}]}
    stop_supervised!(Watcher)

    watch(server(), max_backoff: 10_000)
    answer("LOGIN", &"#{&1} NO 密码错误\r\n")
    assert_receive {:blop, :disconnected, "INBOX", {"NO", ["密码错误"]}}
  end
end
