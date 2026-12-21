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
end
