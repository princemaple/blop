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

      receive do
        {:send_result, result} -> result
      after
        0 -> :ok
      end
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

  test "data arriving steadily extends the deadline, by at most one timeout" do
    client = client()
    Agent.update(client, &%{&1 | timeout: 200})
    body = String.duplicate("x", 4_000)

    reply("* 1 FETCH (BODY[1] {20000}\r\n")

    for _ <- 1..5 do
      reply(fn _ ->
        Process.sleep(60)
        {:ok, body}
      end)
    end

    reply(")\r\nEX1 OK done\r\n")

    assert {:ok, bytes} = Client.fetch_section(client, 1, "1")
    assert byte_size(bytes) == 20_000
    for _ <- 1..7, do: assert_received({:recv, timeout} when timeout <= 200)
  end

  test "a trickle inside a literal does not extend the deadline" do
    client = client()
    Agent.update(client, &%{&1 | timeout: 100})
    reply("* 1 FETCH (BODY[1] {20000}\r\n")

    for _ <- 1..20 do
      reply(fn _ ->
        Process.sleep(20)
        {:ok, "x"}
      end)
    end

    assert {:error, :timeout} = Client.fetch_section(client, 1, "1")
  end

  test "APPEND gets a fresh deadline for the reply once the message is sent" do
    client = client()
    partial("+ go")
    partial(" ahead\r\n")
    reply("EX1 OK done\r\n")

    assert {:ok, _} = Client.append(client, "INBOX", "body")
    assert_received {:recv, first}
    assert_received {:recv, second}
    assert_received {:recv, third}
    assert second < first and third > second
  end

  test "APPEND and IDLE skip untagged lines before the continuation" do
    client = client()
    reply("* 23 EXISTS\r\n+ go ahead\r\n")
    reply("EX1 OK done\r\n")
    assert {:ok, [{"EXISTS", 23} | _]} = Client.append(client, "INBOX", "body")
    assert_received {:sent, "body\r\n"}

    reply("* 24 EXISTS\r\n")
    reply("+ idling\r\n")
    reply("EX2 OK done\r\n")
    assert {:ok, [{"EXISTS", 24} | _]} = Client.idle(client)
  end

  test "a rejection after an untagged line is the error" do
    client = client()
    reply("* 23 EXISTS\r\nEX1 NO [TRYCREATE] no such mailbox\r\n")

    assert {:error, "EX1 NO [TRYCREATE] no such mailbox\r\n"} =
             Client.append(client, "Missing", "body")

    refute_received {:sent, "body\r\n"}
  end

  test "DONE is not sent when the server ends IDLE itself" do
    client = client()
    reply("+ idling\r\n")
    reply("* 1 EXISTS\r\nEX1 OK idle ended\r\n")
    assert {:ok, [{"EXISTS", 1} | _]} = Client.idle(client)

    reply("+ idling\r\n")
    reply("EX2 OK idle")
    reply(" ended\r\n")
    assert {:ok, _} = Client.idle(client)
    refute_received {:sent, "DONE\r\n"}

    reply("EX3 OK done\r\n")
    assert {:ok, _} = Client.exec(client, Request.noop())
  end

  test "a receive error is returned when the agent was stopped meanwhile" do
    client = client(socket_module: ClosableSocket)
    reply("+ idling\r\n")

    reply(fn _ ->
      Agent.stop(client)
      {:error, :closed}
    end)

    assert {:error, :closed} = Client.idle(client)
    assert_received :closed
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

  test "DONE is not sent when the server's tagged reply is split inside the tag" do
    client = client()

    reply("+ idling\r\n")
    reply("EX1")
    reply(" OK idle ended\r\n")
    assert {:ok, _} = Client.idle(client)
    refute_received {:sent, "DONE\r\n"}

    reply("+ idling\r\n")
    reply("* 1 EXISTS\r\nE")
    reply("X2 OK idle ended\r\n")
    assert {:ok, [{"EXISTS", 1} | _]} = Client.idle(client)
    refute_received {:sent, "DONE\r\n"}

    reply("EX3 OK done\r\n")
    assert {:ok, _} = Client.exec(client, Request.noop())
  end

  test "APPEND and IDLE skip untagged literals before the continuation" do
    client = client()
    literal = "+ not a continuation\r\nEX1 NO not a rejection\r\n"

    reply("* 1 FETCH (BODY[1] {#{byte_size(literal)}}\r\n+ not a")
    reply(" continuation\r\nEX1 NO not a rejection\r\n)\r\n+ go ahead\r\n")
    reply("EX1 OK done\r\n")

    assert {:ok, [[{:body_section, "1", ^literal}] | _]} =
             Client.append(client, "INBOX", "body")

    assert_received {:sent, "body\r\n"}

    reply("* 1 FETCH (BODY[1] {#{byte_size(literal)}}\r\n#{literal})\r\n")
    reply("+ idling\r\n")
    reply("EX2 OK done\r\n")

    assert {:ok, [[{:body_section, "1", ^literal}] | _]} = Client.idle(client)
  end

  test "a clean tagged rejection keeps the client open, but unexpected or trailing data closes it" do
    client = client(socket_module: ClosableSocket)
    reply("EX1 NO [TRYCREATE] no such mailbox\r\n")

    assert {:error, "EX1 NO [TRYCREATE] no such mailbox\r\n"} =
             Client.append(client, "Missing", "body")

    refute_received :closed
    reply("EX2 OK done\r\n")
    assert {:ok, _} = Client.exec(client, Request.noop())

    # An untagged/malformed unexpected line leaves framing uncertain and must close the client.
    reply("UNEXPECTED\r\n")
    assert {:error, "UNEXPECTED\r\n"} = Client.append(client, "INBOX", "body")
    assert_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())

    # A tagged rejection followed by trailing data in the same read must also close the client.
    client = client(socket_module: ClosableSocket)
    reply("EX1 NO rejected\r\nTRAILING\r\n")
    assert {:error, "EX1 NO rejected\r\n"} = Client.append(client, "INBOX", "body")
    assert_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())
  end

  test "updates after a rejection in the same read are kept for the next command" do
    literal = "EX2 OK not a reply\r\n"

    for replies <- [
          ["EX1 NO full\r\n* 5 EXISTS\r\n"],
          ["EX1 NO full\r\n* 5 EXISTS\r\n* 1 RECENT\r\n"],
          ["EX1 NO full\r\n* 5 EXISTS", "\r\n"],
          [
            "EX1 NO full\r\n* 1 FETCH (BODY[1] {#{byte_size(literal)}}\r\nEX2",
            " OK not a reply\r\n)\r\n"
          ]
        ],
        command <- [&Client.append(&1, "INBOX", "body"), &Client.idle/1] do
      client = client(socket_module: ClosableSocket)
      Enum.each(replies, &reply/1)
      assert {:error, "EX1 NO full\r\n"} = command.(client)
      refute_received :closed

      reply("EX2 OK done\r\n")
      assert {:ok, [update | rest]} = Client.exec(client, Request.noop())
      assert update in [{"EXISTS", 5}, [{:body_section, "1", literal}]]
      assert {_, ["done"]} = List.last(rest)
    end
  end

  test "a kept update that never completes closes the client" do
    client = client(socket_module: ClosableSocket)
    reply("EX1 NO full\r\n* 5 EX")
    reply({:error, :timeout})
    assert {:error, "EX1 NO full\r\n"} = Client.append(client, "INBOX", "body")
    refute_received :closed
    assert {:error, :timeout} = Client.exec(client, Request.noop())
    assert_received :closed
    refute_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())
  end

  test "updates after any reply in the same read are kept for the next command" do
    client = client(socket_module: ClosableSocket)
    reply("* 3 EXISTS\r\nEX1 OK done\r\n* 4 EXISTS\r\n* 5 EXPUNGE")
    assert {:ok, [{"EXISTS", 3}, {_, ["done"]}]} = Client.exec(client, Request.noop())

    reply("\r\n+ go ahead\r\n")
    reply("EX2 OK done\r\n")

    assert {:ok, [{"EXISTS", 4}, {"EXPUNGE", 5}, {_, ["done"]}]} =
             Client.append(client, "INBOX", "body")

    # replies that no longer match the commands
    reply("EX3 OK done\r\nTRAILING\r\n")
    assert {:ok, [{_, ["done"]}]} = Client.exec(client, Request.noop())
    assert_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())
  end

  test "IDLE with a time limit ends quietly, and a late refusal of DONE is skipped" do
    client = client()
    reply("+ idling\r\n")
    reply({:error, :timeout})
    reply("EX1 OK idle ended by the server\r\n")
    assert {:ok, [{_, [_]}]} = Client.idle(client, 50)
    assert_received {:sent, "DONE\r\n"}
    assert_received {:recv, 50}

    reply("DONE BAD unknown command\r\n* 4 EXISTS\r\nEX2 OK done\r\n")
    assert {:ok, [{"EXISTS", 4}, {_, ["done"]}]} = Client.exec(client, Request.noop())
  end

  test "status text that ends like a literal is not one" do
    client = client()
    reply("* OK notice {0}\r\n+ ready\r\n")
    reply("EX1 OK done\r\n")
    assert {:ok, _} = Client.append(client, "INBOX", "body")
    assert_received {:sent, "body\r\n"}

    reply("* OK odd {20}\r\n+ idling\r\n")
    reply("* 1 EXISTS\r\n")
    reply("EX2 OK done\r\n")
    assert {:ok, _} = Client.idle(client)
    assert_received {:sent, "DONE\r\n"}

    reply("* OK notice {20}\r\nEX3 OK done\r\n")
    assert {:ok, _} = Client.exec(client, Request.noop())
  end

  test "small chunks arriving at 8 KB/s or faster still extend the deadline" do
    client = client()
    Agent.update(client, &%{&1 | timeout: 150})

    reply("* 1 FETCH (BODY[1] {10000}\r\n")

    for _ <- 1..5 do
      reply(fn _ ->
        Process.sleep(40)
        {:ok, "xxxx"}
      end)

      for _ <- 1..499, do: reply("xxxx")
    end

    reply(")\r\nEX1 OK done\r\n")

    assert {:ok, bytes} = Client.fetch_section(client, 1, "1")
    assert byte_size(bytes) == 10_000
  end

  test "send errors close and invalidate the client at every stage" do
    # Failure on the initial command send.
    client = client(socket_module: ClosableSocket)
    send(self(), {:send_result, {:error, :econnreset}})
    assert {:error, :econnreset} = Client.exec(client, Request.noop())
    assert_received :closed
    refute_received {:recv, _}
    assert {:error, :closed} = Client.exec(client, Request.noop())

    # Failure when sending the APPEND literal body.
    client = client(socket_module: ClosableSocket)
    reply("+ go ahead\r\n")
    send(self(), {:send_result, :ok})
    send(self(), {:send_result, {:error, :epipe}})
    assert {:error, :epipe} = Client.append(client, "INBOX", "body")
    assert_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())

    # Failure when sending DONE in IDLE.
    client = client(socket_module: ClosableSocket)
    reply("+ idling\r\n")
    reply("* 1 EXISTS\r\n")
    send(self(), {:send_result, :ok})
    send(self(), {:send_result, {:error, :closed}})
    assert {:error, :closed} = Client.idle(client)
    assert_received :closed
    assert {:error, :closed} = Client.exec(client, Request.noop())
  end

  test "text and names outside ASCII are returned as the server sent them" do
    client = client()
    latin1 = <<0xE9, ?t, 0xE9>>

    for {text, n} <- Enum.with_index(["été", "登录成功", latin1, "plain"]) do
      reply("* OK #{text}\r\nEX#{2 * n + 1} OK #{text}\r\n")
      assert {:ok, [[^text], {_, [^text]}]} = Client.exec(client, Request.noop())
      reply("EX#{2 * n + 2} NO [ALERT] #{text}\r\n")
      assert {:error, {"NO", parts}} = Client.exec(client, Request.noop())
      assert List.last(parts) == text
    end

    reply("* LIST () \"/\" \"#{latin1}\"\r\n* LIST () \"/\" \"草稿\"\r\nEX9 OK done\r\n")

    assert [%{name: ^latin1, delimiter: "/"} = first, %{name: "草稿", delimiter: "/"} = second] =
             Client.list(client)

    assert Blop.Mailbox.decode_name(first) == latin1
    assert Blop.Mailbox.decode_name(second) == "草稿"
    assert inspect(second) =~ "草稿"
    assert inspect(first) =~ "Blop.Mailbox"
  end

  test "a refusal is returned as one when the reply cannot be read" do
    client = client()
    reply("* UNHEARD OF\r\nEX1 NO over quota\r\n")
    assert {:error, {"NO", ["over quota"]}} = Client.exec(client, Request.noop())
    reply("EX2 BAD\r\n")
    assert {:error, {"BAD", [""]}} = Client.exec(client, Request.noop())
    reply("* UNHEARD OF\r\nEX3 OK done\r\n")
    assert {:error, {:parse_error, _, _}} = Client.exec(client, Request.noop())
  end

  test "login succeeds and fails with text outside ASCII" do
    client = client()
    reply("EX1 NO 密码错误\r\n")
    assert {:error, {"NO", ["密码错误"]}} = Client.login(client, "user", "pass")
    reply("EX2 OK 登录成功\r\n")
    assert :ok = Client.login(client, "user", "pass")
  end
end
