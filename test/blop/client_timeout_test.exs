defmodule Blop.ClientTimeoutTest do
  use ExUnit.Case, async: true

  alias Blop.{Client, Request}

  # The test process is the socket. Record every operation, including attempts to
  # read after an error. This adapter deliberately has no close/1.
  defmodule Socket do
    def connect(_host, _port, opts, timeout) do
      Process.sleep(Keyword.get(opts, :delay, 0))
      Kernel.send(self(), {:connect, timeout})
      {:ok, self()}
    end

    def send(pid, data) do
      Kernel.send(pid, {:sent, data})
      :ok
    end

    def recv(pid, 0, timeout) do
      Kernel.send(pid, {:recv, timeout})

      receive do
        {:reply, fun} when is_function(fun) -> fun.(timeout)
        {:reply, {:error, _} = error} -> error
        {:reply, data} -> {:ok, data}
      after
        0 -> {:error, :unexpected_read}
      end
    end
  end

  defmodule ClosableSocket do
    defdelegate connect(host, port, opts, timeout), to: Socket
    defdelegate send(pid, data), to: Socket
    defdelegate recv(pid, length, timeout), to: Socket

    def close(pid) do
      Kernel.send(pid, :closed)
      :ok
    end
  end

  defp reply(data), do: send(self(), {:reply, data})

  # Compare the timeouts passed to the adapter rather than the wall time of the test.
  defp partial(data) do
    reply(fn _ ->
      Process.sleep(5)
      {:ok, data}
    end)
  end

  defp client(opts \\ []) do
    reply("* OK ready\r\n")
    opts = Keyword.merge([host: "test", socket_module: Socket], opts)
    {:ok, client} = Client.new(opts)
    Agent.update(client, &%{&1 | logged_in: true})
    assert_received {:recv, _}
    client
  end

  test "connecting and reading a split greeting share one timeout" do
    partial("* OK ready\r")
    reply("\n")

    assert {:ok, client} =
             Client.new([{:host, "test"}, {:socket_module, Socket}, {Socket, [delay: 5]}])

    assert Client.info(client, :capability) == "* OK ready\r\n"
    assert_received {:connect, timeout}
    assert_received {:recv, first}
    assert_received {:recv, second}
    assert first < timeout and second < first
  end

  test "a connection that used up the timeout is closed without reading a greeting" do
    assert {:error, :timeout} =
             Client.new(host: "test", socket_module: ClosableSocket, timeout: 0)

    assert_received :closed
    refute_received {:recv, _}
  end

  test "a partial reply does not reset the timeout for exec or raw FETCH" do
    client = client()
    partial("EX1 O")
    reply("K done\r\n")
    assert {:ok, _} = Client.exec(client, Request.noop())
    assert_received {:recv, first}
    assert_received {:recv, second}
    assert second < first

    partial("* 1 FETCH (BODY[1] {3}\r\na")
    reply("bc)\r\nEX2 OK done\r\n")
    assert {:ok, "abc"} = Client.fetch_section(client, 1, "1")
    assert_received {:recv, first}
    assert_received {:recv, second}
    assert second < first
  end

  test "APPEND shares a deadline across the continuation and tagged reply" do
    client = client()
    partial("+ go")
    partial(" ahead\r\n")
    reply("EX1 OK done\r\n")

    assert {:ok, _} = Client.append(client, "INBOX", "body")
    assert_received {:recv, first}
    assert_received {:recv, second}
    assert_received {:recv, third}
    assert second < first and third < second
  end

  test "only the wait for an IDLE update is unlimited" do
    client = client()
    reply("+ idling\r\n")
    reply("* 1 EXISTS\r\n")
    partial("EX1 OK")
    reply(" done\r\n")

    assert {:ok, [{"EXISTS", 1} | _]} = Client.idle(client)
    assert_received {:recv, continuation}
    assert is_integer(continuation)
    assert_received {:recv, :infinity}
    assert_received {:sent, "DONE\r\n"}
    assert_received {:recv, first}
    assert_received {:recv, second}
    assert is_integer(first) and second < first
  end

  test "IDLE keeps the update that follows a split continuation in the same read" do
    client = client(timeout: :infinity)
    reply("+ idl")
    reply("ing\r\n* 2 EXISTS\r\n* OK ")
    reply("EX1 OK only update text\r\n")
    reply("EX1 OK done\r\n")

    assert {:ok, [{"EXISTS", 2} | _]} = Client.idle(client)
    assert_received {:connect, :infinity}
    for _ <- 1..4, do: assert_received({:recv, :infinity})
  end

  test "an adapter that returns a late reply cannot extend the deadline" do
    client = client(socket_module: ClosableSocket)
    Agent.update(client, &%{&1 | timeout: 100})
    partial("EX1 O")

    reply(fn timeout ->
      Process.sleep(timeout + 1)
      {:ok, "K late\r\n"}
    end)

    assert {:error, :timeout} = Client.exec(client, Request.noop())
    assert_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())
  end

  test "a late reply is left unread even without close/1" do
    client = client()
    reply({:error, :timeout})
    reply("EX1 OK late\r\n")
    assert {:error, :timeout} = Client.exec(client, Request.noop())
    assert_received {:sent, _}
    assert_received {:recv, _}

    assert {:error, :closed} = Client.exec(client, Request.noop())
    assert {:error, :closed} = Client.login(client, "user", "pass")
    assert {:error, :closed} = Client.append(client, "INBOX", "body")
    assert {:error, :closed} = Client.idle(client)
    assert {:error, :closed} = Client.fetch(client)
    assert {:error, :closed} = Client.fetch_section(client, 1, "1")
    assert {:error, :closed} = Client.fetch_structure(client, 1)
    assert Client.info(client, :tag_number) == 2
    refute_received {:sent, _}
    refute_received {:recv, _}
    assert_received {:reply, "EX1 OK late\r\n"}
  end

  test "a receive error before login takes precedence over the login check" do
    reply("* OK ready\r\n")
    {:ok, client} = Client.new(host: "test", socket_module: Socket)
    reply({:error, :timeout})
    assert {:error, :timeout} = Client.login(client, "user", "pass")
    assert {:error, :closed} = Client.list(client)
    assert {:error, :closed} = Client.fetch_structure(client, 1)
  end

  test "receive errors invalidate the client at every stage" do
    append = &Client.append(&1, "INBOX", "body")
    update = "* 1 EXISTS\r\n"

    for {command, replies} <- [
          {append, []},
          {append, ["+ ready\r\n"]},
          {&Client.idle/1, []},
          {&Client.idle/1, ["+ idling\r\n"]},
          {&Client.idle/1, ["+ idling\r\n", update]},
          {&Client.fetch_structure(&1, 1), []}
        ] do
      client = client()
      Enum.each(replies, &reply/1)
      reply({:error, :econnreset})
      assert {:error, :econnreset} = command.(client)
      assert {:error, :closed} = Client.exec(client, Request.noop())
    end
  end
end
