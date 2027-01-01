defmodule Blop.ClientTest do
  use ExUnit.Case
  alias Blop.Client

  defmodule MockServer do
    def start_link do
      Task.start_link(fn -> loop([]) end)
    end

    defp loop(state) do
      receive do
        {:socket_recv, caller} ->
          # If we have a queued response, send it
          case state do
            [head | tail] ->
              send(caller, {:socket_reply, head})
              loop(tail)

            [] ->
              # Wait for more instructions or hang?
              # For now, let's reply with empty if nothing, to avoid timeout?
              # Or better, the test should have queued it.
              send(caller, {:socket_reply, ""})
              loop(state)
          end

        {:socket_send, _data} ->
          # Record sent data?
          # Send back to test process if we want to assert?
          # We can forward to a "controller" pid if stored in state.
          loop(state)

        {:queue_response, response} ->
          loop(state ++ [response])

        {:set_controller, _pid} ->
          # This allows verifying sent messages
          # TODO: store pid to forward messages
          loop(state)
      end
    end
  end

  # Better Mock Server driven by the Test Process
  def start_server do
    test_pid = self()
    Task.start_link(fn -> server_loop(test_pid) end)
  end

  defp server_loop(test_pid) do
    receive do
      {:socket_recv, caller} ->
        # Ask test what to reply
        send(test_pid, {:server_get_reply, caller})
        # Test will reply to caller directly or tell us what to reply
        server_loop(test_pid)

      {:socket_send, data} ->
        # Tell test what was received
        send(test_pid, {:server_received, data})
        server_loop(test_pid)

      :socket_closed ->
        send(test_pid, :server_closed)
        server_loop(test_pid)
    end
  end

  defp new_client(opts) do
    {:ok, server_pid} = start_server()

    task =
      Task.async(fn ->
        Client.new(
          [
            host: "test",
            socket_module: Blop.MockSocket,
            "Elixir.Blop.MockSocket": [server_pid: server_pid]
          ] ++ opts
        )
      end)

    assert_receive {:server_get_reply, caller}
    send(caller, {:socket_reply, "* OK [CAPABILITY IMAP4rev1] MockServer ready\r\n"})

    {task, server_pid}
  end

  describe "commands" do
    setup do
      {:ok, server_pid} = start_server()

      task =
        Task.async(fn ->
          Client.new(
            host: "test",
            socket_module: Blop.MockSocket,
            "Elixir.Blop.MockSocket": [server_pid: server_pid]
          )
        end)

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "* OK [CAPABILITY IMAP4rev1] MockServer ready\r\n"})

      {:ok, client} = Task.await(task)
      {:ok, client: client, server_pid: server_pid}
    end

    test "login", %{client: client} do
      login_task = Task.async(fn -> Client.login(client, "user", "pass") end)

      assert_receive {:server_received, cmd}
      assert cmd =~ ~r/EX\d+ LOGIN user pass\r\n/
      [tag, _] = String.split(cmd, " ", parts: 2)

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "#{tag} OK LOGIN completed\r\n"})

      assert :ok = Task.await(login_task)
      assert Client.info(client).logged_in
    end

    test "list", %{client: client} do
      # Mock login state
      Agent.update(client, fn state -> Map.put(state, :logged_in, true) end)

      list_task = Task.async(fn -> Client.list(client) end)

      assert_receive {:server_received, cmd}
      assert cmd =~ ~r/EX\d+ LIST "" \*\r\n/
      [tag, _] = String.split(cmd, " ", parts: 2)

      assert_receive {:server_get_reply, caller}

      send(
        caller,
        {:socket_reply,
         "* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n#{tag} OK LIST completed\r\n"}
      )

      result = Task.await(list_task)
      assert [%Blop.Mailbox{name: "INBOX"}] = result
    end

    test "subscribe and unsubscribe", %{client: client} do
      Agent.update(client, fn state -> Map.put(state, :logged_in, true) end)

      for {name, function} <- [
            {"SUBSCRIBE", &Client.subscribe/2},
            {"UNSUBSCRIBE", &Client.unsubscribe/2}
          ],
          {status, expected} <- [
            {"OK done", :ok},
            {"NO no such mailbox", {:error, {"NO", ["no such mailbox"]}}}
          ] do
        task = Task.async(fn -> function.(client, "My Folder") end)

        assert_receive {:server_received, cmd}
        [tag, rest] = String.split(cmd, " ", parts: 2)
        assert rest == ~s(#{name} "My Folder"\r\n)

        assert_receive {:server_get_reply, caller}
        send(caller, {:socket_reply, "#{tag} #{status}\r\n"})
        assert Task.await(task) == expected
      end
    end

    test "list_subscribed leaves the mailboxes of the client alone", %{client: client} do
      listed = [%Blop.Mailbox{name: "INBOX", exists: 3}]
      Agent.update(client, &%{&1 | logged_in: true, mailboxes: listed})

      task = Task.async(fn -> Client.list_subscribed(client) end)

      assert_receive {:server_received, cmd}
      [tag, rest] = String.split(cmd, " ", parts: 2)
      assert rest == ~s(LSUB "" *\r\n)

      assert_receive {:server_get_reply, caller}

      send(
        caller,
        {:socket_reply,
         ~s|* LSUB () "/" "INBOX"\r\n* LSUB (\\Noselect) "/" "My Folder"\r\n#{tag} OK done\r\n|}
      )

      assert Task.await(task) == [
               %Blop.Mailbox{name: "INBOX", delimiter: "/", flags: []},
               %Blop.Mailbox{name: "My Folder", delimiter: "/", flags: ["Noselect"]}
             ]

      assert Client.info(client, :mailboxes) == listed
    end

    test "select", %{client: client} do
      Agent.update(client, fn state ->
        state
        |> Map.put(:logged_in, true)
        |> Map.put(:mailboxes, [%Blop.Mailbox{name: "INBOX"}])
      end)

      select_task = Task.async(fn -> Client.select(client, "INBOX") end)

      assert_receive {:server_received, cmd}
      assert cmd =~ ~r/EX\d+ SELECT "INBOX"\r\n/
      [tag, _] = String.split(cmd, " ", parts: 2)

      assert_receive {:server_get_reply, caller}

      send(
        caller,
        {:socket_reply,
         "* 172 EXISTS\r\n* 1 RECENT\r\n#{tag} OK [READ-WRITE] SELECT completed\r\n"}
      )

      result = Task.await(select_task)
      assert %Blop.Mailbox{name: "INBOX", exists: 172, recent: 1} = result
      assert Client.info(client, :selected_mailbox).name == "INBOX"
    end

    test "append", %{client: client} do
      Agent.update(client, fn state -> Map.put(state, :logged_in, true) end)

      append_task =
        Task.async(fn ->
          Client.append(client, "INBOX", "Body Content", ["\\Seen"], "25-Dec-2025 10:00:00 +0000")
        end)

      assert_receive {:server_received, cmd}
      assert cmd =~ ~r/EX\d+ APPEND "INBOX" \(\\Seen\) "25-Dec-2025 10:00:00 \+0000" \{12\}\r\n/
      [tag, _] = String.split(cmd, " ", parts: 2)

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "+ go ahead\r\n"})

      assert_receive {:server_received, content}
      assert content == "Body Content\r\n"

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "#{tag} OK APPEND completed\r\n"})

      assert {:ok, _} = Task.await(append_task)
    end

    test "idle", %{client: client} do
      Agent.update(client, fn state -> Map.put(state, :logged_in, true) end)

      idle_task = Task.async(fn -> Client.idle(client) end)

      # 1. Check IDLE sent
      assert_receive {:server_received, cmd}
      assert cmd =~ ~r/EX\d+ IDLE\r\n/
      [tag, _] = String.split(cmd, " ", parts: 2)

      # 2. Reply +
      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "+ idling\r\n"})

      # 3. Client calls recv again for update
      assert_receive {:server_get_reply, caller}
      # Send update
      send(caller, {:socket_reply, "* 1 EXISTS\r\n"})

      # 4. Check DONE sent
      assert_receive {:server_received, done_cmd}
      assert done_cmd == "DONE\r\n"

      # 5. Client calls recv for final tag
      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "#{tag} OK IDLE terminated\r\n"})

      # 6. Verify return
      result = Task.await(idle_task)

      # The parser/response extraction should return {:ok, list_of_responses}
      # Inspecting Response.ex:
      # "EXISTS" n -> Map.put(acc, :exists, n) is done in CLIENT.SELECT.
      # Response.extract returns: {:ok, Enum.map(parts, ...)}
      # If part is: {:mailbox_data, [{:number, number}, "EXISTS"]}
      # Response.extract_message_data handles structure.
      # Let's check Response.ex for EXISTS handling.

      # Response.ex:
      # defp extract_message_data({:response_data, ["*", {:mailbox_data, [{:number, number}, property]}]}) do
      #   {property, number}
      # end
      # So it returns {"EXISTS", 1}

      assert {:ok, responses} = result
      assert {"EXISTS", 1} in responses
    end
  end

  describe "robustness" do
    test "a silent server yields a timeout error and closes the socket" do
      {task, _server} = new_client(timeout: 50)
      {:ok, client} = Task.await(task)
      Agent.update(client, &Map.put(&1, :logged_in, true))

      list_task = Task.async(fn -> Client.list(client) end)

      assert_receive {:server_received, _cmd}
      assert_receive {:server_get_reply, _caller}

      assert {:error, :timeout} = Task.await(list_task)
      assert_receive :server_closed
      assert Client.info(client).mailboxes == []
    end

    test "a tagged reply split across chunks is recognised" do
      {task, _server} = new_client([])
      {:ok, client} = Task.await(task)
      Agent.update(client, &Map.put(&1, :logged_in, true))

      list_task = Task.async(fn -> Client.list(client) end)

      assert_receive {:server_received, cmd}
      [tag, _] = String.split(cmd, " ", parts: 2)
      {first, rest} = String.split_at(tag, 2)

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n#{first}"})

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "#{rest} OK LIST completed\r\n"})

      assert [%Blop.Mailbox{name: "INBOX"}] = Task.await(list_task)
    end

    test "new/1 returns an error when the automatic login is rejected" do
      {task, _server} = new_client(login: {"user", "wrong"})

      assert_receive {:server_received, cmd}
      [tag, _] = String.split(cmd, " ", parts: 2)

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "#{tag} NO Login fail\r\n"})

      assert {:error, _} = Task.await(task)
    end

    test "a rejected login is returned to the caller and not logged" do
      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          {task, _server} = new_client(login: {"user", "wrong"})

          assert_receive {:server_received, cmd}
          [tag, _] = String.split(cmd, " ", parts: 2)

          assert_receive {:server_get_reply, caller}
          send(caller, {:socket_reply, "#{tag} NO Login fail\r\n"})

          assert {:error, {"NO", _}} = Task.await(task)
        end)

      assert log == ""
    end

    test "login/3 returns a rejection without logging it" do
      {task, _server} = new_client([])
      {:ok, client} = Task.await(task)

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          login_task = Task.async(fn -> Client.login(client, "user", "wrong") end)

          assert_receive {:server_received, cmd}
          [tag, _] = String.split(cmd, " ", parts: 2)

          assert_receive {:server_get_reply, caller}
          send(caller, {:socket_reply, "#{tag} NO Login fail\r\n"})

          assert {:error, {"NO", _}} = Task.await(login_task)
        end)

      assert log == ""
      refute Client.info(client).logged_in
    end

    test "a server that never greets is an error for the caller, not for the log" do
      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          {:ok, server_pid} = start_server()

          task =
            Task.async(fn ->
              Client.new(
                host: "test",
                timeout: 50,
                socket_module: Blop.MockSocket,
                "Elixir.Blop.MockSocket": [server_pid: server_pid]
              )
            end)

          assert_receive {:server_get_reply, _caller}
          assert {:error, :timeout} = Task.await(task)
        end)

      assert log == ""
    end

    test "new/1 returns an error when the server never greets" do
      {:ok, server_pid} = start_server()

      task =
        Task.async(fn ->
          Client.new(
            host: "test",
            timeout: 50,
            socket_module: Blop.MockSocket,
            "Elixir.Blop.MockSocket": [server_pid: server_pid]
          )
        end)

      assert_receive {:server_get_reply, _caller}
      assert {:error, :timeout} = Task.await(task)
    end

    test "the password is not written to the debug log" do
      {task, _server} = new_client([])
      {:ok, client} = Task.await(task)

      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          login_task = Task.async(fn -> Client.login(client, "user", "s3cret") end)

          assert_receive {:server_received, cmd}
          [tag, _] = String.split(cmd, " ", parts: 2)

          assert_receive {:server_get_reply, caller}
          send(caller, {:socket_reply, "#{tag} OK LOGIN completed\r\n"})

          assert :ok = Task.await(login_task)
        end)

      assert log =~ "LOGIN user [REDACTED]"
      refute log =~ "s3cret"
    end
  end

  describe "fetch_structure and fetch_section" do
    @structure ~S|(("text" "plain" ("charset" "utf-8") NIL NIL "7BIT" 5 1 NIL NIL NIL)| <>
                 ~S|("application" "pdf" ("name" "a.pdf") NIL NIL "base64" 8 NIL ("attachment" ("filename" "a.pdf")) NIL) "mixed" ("boundary" "b") NIL NIL)|

    setup do
      {task, _server} = new_client(timeout: 200)
      {:ok, client} = Task.await(task)
      Agent.update(client, &Map.put(&1, :logged_in, true))
      {:ok, client: client}
    end

    defp reply_to_next(fun) do
      assert_receive {:server_received, cmd}
      [tag, rest] = String.split(cmd, " ", parts: 2)
      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, fun.(tag)})
      rest
    end

    test "fetch_structure sends BODYSTRUCTURE and parses the nested reply", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, 3) end)

      sent =
        reply_to_next(fn tag ->
          "* 3 FETCH (BODYSTRUCTURE #{@structure})\r\n#{tag} OK FETCH completed\r\n"
        end)

      assert sent == "FETCH 3 BODYSTRUCTURE\r\n"

      assert {:ok, %{subtype: "mixed", parts: [%{section: "1"}, %{section: "2", size: 8}]}} =
               Task.await(task)
    end

    test "fetch_structure finds BODYSTRUCTURE after other items", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, "2") end)

      reply_to_next(fn tag ->
        "* 2 FETCH (UID 9 BODYSTRUCTURE (\"text\" \"plain\" NIL NIL NIL \"7bit\" 1 1) FLAGS (\\Seen))\r\n" <>
          "#{tag} OK done\r\n"
      end)

      assert {:ok, %{section: "1", type: "text"}} = Task.await(task)
    end

    test "fetch_structure returns not_found when no message matches", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, 99) end)
      reply_to_next(fn tag -> "#{tag} OK FETCH completed\r\n" end)
      assert {:error, :not_found} = Task.await(task)
    end

    test "NO and BAD replies are errors", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, 1) end)
      reply_to_next(fn tag -> "#{tag} NO no mailbox selected\r\n" end)
      assert {:error, {"NO", "no mailbox selected"}} = Task.await(task)

      task = Task.async(fn -> Client.fetch_section(client, 1, "1") end)
      reply_to_next(fn tag -> "#{tag} BAD syntax\r\n" end)
      assert {:error, {"BAD", "syntax"}} = Task.await(task)
    end

    test "a garbled structure is an error", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, 1) end)

      reply_to_next(fn tag ->
        "* 1 FETCH (BODYSTRUCTURE (\"text\" \"plain\"\r\n#{tag} OK done\r\n"
      end)

      assert {:error, _} = Task.await(task)
    end

    test "fetch_structure times out and closes the socket", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, 1) end)
      assert_receive {:server_received, _}
      assert_receive {:server_get_reply, _caller}
      assert {:error, :timeout} = Task.await(task)
      assert_receive :server_closed
    end

    test "fetch_section sends BODY.PEEK and returns the literal bytes", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "1.2") end)
      bytes = "JVBE\r\nRi0=)\r\nEX1 OK x\r\n"

      sent =
        reply_to_next(fn tag ->
          "* 1 FETCH (BODY[1.2] {#{byte_size(bytes)}}\r\n#{bytes})\r\n#{tag} OK done\r\n"
        end)

      assert sent == "FETCH 1 BODY.PEEK[1.2]\r\n"
      assert {:ok, ^bytes} = Task.await(task)
    end

    test "fetch_section reassembles a literal split across chunks", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "2") end)
      assert_receive {:server_received, cmd}
      [tag, _] = String.split(cmd, " ", parts: 2)

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "* 1 FETCH (BODY[2] {8}\r\nJVB"})
      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "ERi0=)\r\n#{tag} OK done\r\n"})

      assert {:ok, "JVBERi0="} = Task.await(task)
    end

    test "fetch_section returns not_found for a NIL part and accepts TEXT", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "text") end)

      sent =
        reply_to_next(fn tag ->
          "* 1 FETCH (BODY[TEXT] NIL)\r\n#{tag} OK done\r\n"
        end)

      assert sent == "FETCH 1 BODY.PEEK[TEXT]\r\n"
      assert {:error, :not_found} = Task.await(task)
    end

    test "fetch_section times out and closes the socket", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "1") end)
      assert_receive {:server_received, _}
      assert_receive {:server_get_reply, _caller}
      assert {:error, :timeout} = Task.await(task)
      assert_receive :server_closed
    end

    test "invalid arguments are rejected before anything is sent", %{client: client} do
      for section <- ["", "1; LOGOUT", "1 2", "1.", ".1", "a", "1)] BODY[", "1.TEXT.2", nil, 1] do
        assert {:error, :invalid_section} = Client.fetch_section(client, 1, section)
      end

      for sequence <- ["", "1 2", "1\r\nA LOGOUT", "a", "1:", "1:2:3", "-1"] do
        assert {:error, :invalid_sequence} = Client.fetch_section(client, sequence, "1")
        assert {:error, :invalid_sequence} = Client.fetch_structure(client, sequence)
      end

      assert {:error, :invalid_sequence} = Client.fetch_structure(client, -1)
      refute_receive {:server_received, _}, 50
    end

    test "valid sections and sequences are accepted", %{client: client} do
      for section <- ["1", "1.2.3", "2.MIME", "1.1.HEADER", "3.TEXT", "HEADER"] do
        task = Task.async(fn -> Client.fetch_section(client, "1:2", section) end)
        sent = reply_to_next(fn tag -> "#{tag} OK done\r\n" end)
        assert sent == "FETCH 1:2 BODY.PEEK[#{String.upcase(section)}]\r\n"
        assert {:error, :not_found} = Task.await(task)
      end
    end

    test "they require a login" do
      {task, _server} = new_client([])
      {:ok, client} = Task.await(task)
      assert {:error, :not_logged_in} = Client.fetch_structure(client, 1)
      assert {:error, :not_logged_in} = Client.fetch_section(client, 1, "1")
      refute_receive {:server_received, _}, 50
    end
  end

  describe "fetch replies" do
    setup do
      {task, _server} = new_client(timeout: 200)
      {:ok, client} = Task.await(task)
      Agent.update(client, &Map.put(&1, :logged_in, true))
      {:ok, client: client}
    end

    test "a line that looks like the tagged reply inside a literal does not end the reply",
         %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "2") end)
      assert_receive {:server_received, cmd}
      [tag, _] = String.split(cmd, " ", parts: 2)
      bytes = "start\r\n#{tag} OK fake\r\nrest\r\n#{tag} NO fake\r\n"

      # the first chunk ends right after the fake tagged line
      assert_receive {:server_get_reply, caller}

      send(
        caller,
        {:socket_reply, "* 1 FETCH (BODY[2] {#{byte_size(bytes)}}\r\nstart\r\n#{tag} OK fake\r\n"}
      )

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "rest\r\n#{tag} NO fake\r\n)\r\n#{tag} OK done\r\n"})

      assert {:ok, ^bytes} = Task.await(task)
    end

    test "the same literal with a chunk boundary inside the fake tagged line", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "2") end)
      assert_receive {:server_received, cmd}
      [tag, _] = String.split(cmd, " ", parts: 2)
      bytes = "ab\r\n#{tag} OK fake\r\ncd"

      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "* 1 FETCH (BODY[2] {#{byte_size(bytes)}}\r\nab\r\n#{tag}"})
      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, " OK fake\r\n"})
      assert_receive {:server_get_reply, caller}
      send(caller, {:socket_reply, "cd)\r\n#{tag} OK done\r\n"})

      assert {:ok, ^bytes} = Task.await(task)
    end

    test "attributes may come before the requested one", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 1, "1") end)

      reply_to_next(fn tag ->
        "* 1 FETCH (FLAGS (\\Seen) INTERNALDATE \"17-Jul-1996 02:44:25 -0700\" UID 4 BODY[1] {5}\r\nhello)\r\n" <>
          "#{tag} OK done\r\n"
      end)

      assert {:ok, "hello"} = Task.await(task)
    end

    test "a quoted section value is accepted, and empty is not NIL", %{client: client} do
      quoted = Task.async(fn -> Client.fetch_section(client, 1, "1") end)
      reply_to_next(fn tag -> "* 1 FETCH (BODY[1] \"he\\\"llo\")\r\n#{tag} OK done\r\n" end)
      assert {:ok, ~s(he"llo)} = Task.await(quoted)

      empty = Task.async(fn -> Client.fetch_section(client, 1, "1") end)
      reply_to_next(fn tag -> "* 1 FETCH (BODY[1] \"\")\r\n#{tag} OK done\r\n" end)
      assert {:ok, ""} = Task.await(empty)

      nil_value = Task.async(fn -> Client.fetch_section(client, 1, "1") end)
      reply_to_next(fn tag -> "* 1 FETCH (BODY[1] NIL)\r\n#{tag} OK done\r\n" end)
      assert {:error, :not_found} = Task.await(nil_value)
    end

    test "the structure is found after other attributes and in any case", %{client: client} do
      task = Task.async(fn -> Client.fetch_structure(client, 1) end)

      reply_to_next(fn tag ->
        "* 1 FETCH (FLAGS (\\Seen) bodystructure (\"text\" \"plain\" (\"charset\" \"utf-8\") NIL NIL \"7BIT\" 5 1))\r\n" <>
          "#{tag} OK done\r\n"
      end)

      assert {:ok, %{type: "text", section: "1", encoding: "7bit"}} = Task.await(task)
    end

    test "an unrelated FETCH line before the answer is skipped", %{client: client} do
      task = Task.async(fn -> Client.fetch_section(client, 2, "1") end)

      reply_to_next(fn tag ->
        "* 1 FETCH (FLAGS (\\Seen))\r\n* 2 FETCH (BODY[1] {2}\r\nhi)\r\n#{tag} OK done\r\n"
      end)

      assert {:ok, "hi"} = Task.await(task)
    end

    test "zero is not a message or part number", %{client: client} do
      assert {:error, :invalid_sequence} = Client.fetch_section(client, "0", "1")
      assert {:error, :invalid_sequence} = Client.fetch_structure(client, "1,0")
      assert {:error, :invalid_section} = Client.fetch_section(client, 1, "0.1")
      assert {:error, :invalid_section} = Client.fetch_section(client, 1, "1.0")
      refute_receive {:server_received, _}, 50
    end
  end
end
