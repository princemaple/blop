defmodule Blop.ClientEdgeCasesIntegrationTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Blop.{Client, Mailbox, Request}

  @moduletag :integration

  # GreenMail with `-Dgreenmail.auth.disabled`: any user / password works and
  # accounts are created on first login, so every test uses its own account.
  @host "localhost"
  @port 3143
  # GreenMail with authentication enabled, only alice / secret exists (docker-compose.yml)
  @auth_port 3144

  @conn_opts [socket_module: :gen_tcp, gen_tcp: [:binary, active: false]]

  defp connect(port \\ @port, opts \\ []) do
    Client.new([host: @host, port: port, timeout: 10_000] ++ @conn_opts ++ opts)
  end

  defp login!(port \\ @port, opts \\ []) do
    {:ok, client} = connect(port, opts)
    user = "user#{System.unique_integer([:positive])}"
    :ok = Client.login(client, user, "pass")
    {user, client}
  end

  defp client_with_folder(folder) do
    {user, client} = login!()
    :ok = Client.create(client, folder)
    Client.list(client)
    {user, client}
  end

  defp uniq(prefix),
    do: "#{prefix}#{System.os_time(:millisecond)}x#{System.unique_integer([:positive])}"

  defp text_bodies(%Mail.Message{body: body, parts: parts}) do
    own = if is_binary(body), do: [String.trim(body)], else: []
    own ++ Enum.flat_map(parts, &text_bodies/1)
  end

  defp raw_message(subject, body) do
    "Subject: #{subject}\r\nFrom: a@example.com\r\n\r\n#{body}\r\n"
  end

  # A one-shot TCP server for behaviours GreenMail cannot produce.
  # `script` runs in the acceptor process with the accepted socket.
  defp fake_server(script) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    pid =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen)
        script.(socket)
        :gen_tcp.close(socket)
        :gen_tcp.close(listen)
      end)

    {port, pid}
  end

  defp tag_of(line), do: line |> String.split(" ") |> hd()

  describe "authentication (GreenMail with auth enabled)" do
    test "login with the right password" do
      {:ok, client} = connect(@auth_port)
      assert :ok = Client.login(client, "alice", "secret")
      assert Client.info(client).logged_in
      assert Enum.any?(Client.list(client), &(&1.name == "INBOX"))
    end

    test "login with a wrong password is rejected and the client stays logged out" do
      {:ok, client} = connect(@auth_port)

      log =
        capture_log(fn ->
          assert {:error, {"NO", [text]}} = Client.login(client, "alice", "wrong")
          assert text =~ "Invalid login/password"
        end)

      refute log =~ "Failed to log in"
      refute Client.info(client).logged_in
    end

    test "login for an unknown user is rejected" do
      {:ok, client} = connect(@auth_port)

      capture_log(fn ->
        assert {:error, {"NO", _}} = Client.login(client, "nobody", "secret")
      end)

      refute Client.info(client).logged_in
    end

    test "commands before login do not reach the server" do
      {:ok, client} = connect(@auth_port)
      refute Client.list(client)
      refute Client.select(client, "INBOX")
      refute Client.create(client, "Nope")
      refute Client.subscribe(client, "Nope")
      refute Client.unsubscribe(client, "Nope")
      refute Client.list_subscribed(client)
      refute Client.idle(client)
      refute Client.append(client, "INBOX", "Subject: x\r\n\r\ny")
    end

    test "new/1 with the :login option logs in" do
      assert {:ok, client} = connect(@auth_port, login: {"alice", "secret"})
      assert Client.info(client).logged_in
    end

    test "new/1 with a wrong :login password returns the rejection" do
      capture_log(fn ->
        assert {:error, {"NO", [text]}} = connect(@auth_port, login: {"alice", "wrong"})
        assert text =~ "Invalid login/password"
      end)
    end

    test "the password never shows up in debug logs" do
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :debug], fn ->
          {:ok, client} = connect(@auth_port)
          Client.login(client, "alice", "s3cr3t-pa55")
        end)

      assert log =~ "LOGIN alice [REDACTED]"
      refute log =~ "s3cr3t-pa55"
    end
  end

  describe "connecting" do
    test "refused connection returns an error" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary])
      {:ok, port} = :inet.port(listen)
      :gen_tcp.close(listen)

      capture_log(fn ->
        assert {:error, :econnrefused} = connect(port)
      end)
    end

    test "unresolvable host returns an error" do
      capture_log(fn ->
        assert {:error, :nxdomain} =
                 Client.new([host: "no-such-host.invalid", port: @port] ++ @conn_opts)
      end)
    end

    test "capability from the greeting is stored" do
      {:ok, client} = connect()
      assert Client.info(client, :capability)
    end
  end

  describe "mailboxes" do
    test "select of a missing folder returns the server error and keeps the session usable" do
      {_user, client} = login!()
      Client.list(client)

      assert {:error, {"NO", [text]}} = Client.select(client, "DoesNotExist")
      assert text =~ "No such mailbox"
      assert Client.info(client, :selected_mailbox) == nil

      assert Enum.any?(Client.list(client), &(&1.name == "INBOX"))
      assert %Mailbox{name: "INBOX"} = Client.select(client, "INBOX")
    end

    test "examine selects a mailbox" do
      folder = uniq("ExamineTest")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("one", "body"))
      assert %Mailbox{name: ^folder, exists: 1} = Client.examine(client, folder)
      assert Client.info(client, :selected_mailbox).exists == 1
    end

    test "examine of a missing folder returns the server error" do
      {_user, client} = login!()
      Client.list(client)
      assert {:error, {"NO", _}} = Client.examine(client, "DoesNotExist")
    end

    test "create then list shows the new mailbox and replaces the stored list" do
      {_user, client} = login!()
      one = uniq("Created")
      two = uniq("Created")
      assert Client.info(client, :mailboxes) == []
      assert "INBOX" in (client |> Client.list() |> Enum.map(& &1.name))

      assert :ok = Client.create(client, one)
      assert :ok = Client.create(client, two)

      names = client |> Client.list() |> Enum.map(& &1.name)
      assert Enum.all?(["INBOX", one, two], &(&1 in names))
      assert Client.info(client, :mailboxes) |> Enum.map(& &1.name) == names
      assert Enum.all?(Client.info(client, :mailboxes), &match?(%Mailbox{delimiter: _}, &1))
    end

    test "creating an existing mailbox returns the server error" do
      folder = uniq("Twice")
      {_user, client} = client_with_folder(folder)
      assert {:error, {"NO", [text]}} = Client.create(client, folder)
      assert text =~ "already exists"
    end

    test "list with a pattern only returns matching mailboxes" do
      prefix = uniq("Pattern")
      {_user, client} = client_with_folder(prefix <> "A")
      :ok = Client.create(client, prefix <> "B")
      :ok = Client.create(client, uniq("Other"))

      names = client |> Client.list(~s|""|, prefix <> "*") |> Enum.map(& &1.name) |> Enum.sort()

      assert names == [prefix <> "A", prefix <> "B"]
    end

    test "subscribed mailboxes are kept for the account" do
      folder = uniq("Sub scribed")
      {user, client} = client_with_folder(folder)
      subscribed = fn client -> client |> Client.list_subscribed() |> Enum.map(& &1.name) end

      :ok = Client.unsubscribe(client, folder)
      refute folder in subscribed.(client)

      assert :ok = Client.subscribe(client, folder)
      assert folder in subscribed.(client)

      {:ok, other} = connect()
      :ok = Client.login(other, user, "pass")
      assert folder in subscribed.(other)

      assert :ok = Client.unsubscribe(client, folder)
      refute folder in subscribed.(client)
      assert folder in Enum.map(Client.list(client), & &1.name)

      assert {:error, {"NO", _}} = Client.subscribe(client, uniq("Missing"))
    end

    test "non-ASCII folder names round trip through modified UTF-7" do
      {_user, client} = login!()
      # "été" and "日本語" encoded as IMAP modified UTF-7
      suffix = uniq("")

      for {encoded, decoded} <- [{"&AOk-t&AOk-", "été"}, {"&ZeVnLIqe-", "日本語"}] do
        encoded = encoded <> suffix
        decoded = decoded <> suffix
        assert :ok = Client.create(client, encoded)
        mailboxes = Client.list(client)
        mailbox = Enum.find(mailboxes, &(&1.name == encoded))
        assert mailbox
        assert Mailbox.decode_name(mailbox) == decoded
        assert inspect(mailbox) =~ decoded

        assert {:ok, _} = Client.append(client, encoded, raw_message("in folder", "body"))
        assert %Mailbox{name: ^encoded, exists: 1} = Client.select(client, encoded)
        assert [%Mail.Message{headers: %{"subject" => subject}}] = Client.fetch(client, "1")
        assert subject == "in folder"
      end
    end

    test "a literal ampersand in a folder name is escaped as &-" do
      suffix = uniq("")
      {_user, client} = client_with_folder("R&-D" <> suffix)
      mailbox = Enum.find(Client.info(client, :mailboxes), &(&1.name == "R&-D" <> suffix))
      assert Mailbox.decode_name(mailbox) == "R&D" <> suffix
    end
  end

  describe "append and fetch" do
    test "append keeps flags and the internal date" do
      folder = uniq("AppendMeta")
      {_user, client} = client_with_folder(folder)

      assert {:ok, _} =
               Client.append(
                 client,
                 folder,
                 raw_message("meta", "body"),
                 ["\\Seen", "\\Flagged"],
                 "17-Jul-2024 02:44:25 +0000"
               )

      Client.select(client, folder)

      assert {:ok, [msg, _tagged]} =
               Client.exec(client, Request.fetch("1", "(FLAGS RFC822.SIZE INTERNALDATE)"))

      assert msg[:internal_date] == {"17", "Jul", "2024", "02:44:25", "+0000"}
      assert is_integer(msg[:size])

      flags =
        for {:flag_fetch, [flag: flag]} <- msg[:flags], is_binary(flag), do: flag

      assert Enum.sort(flags) == ["\\Flagged", "\\Seen"]
    end

    test "append accepts a Mail.Message" do
      folder = uniq("AppendMail")
      {_user, client} = client_with_folder(folder)

      message =
        Mail.build()
        |> Mail.put_from("a@example.com")
        |> Mail.put_to("b@example.com")
        |> Mail.put_subject("rendered")
        |> Mail.put_text("from a struct")

      assert {:ok, _} = Client.append(client, folder, message)
      Client.select(client, folder)
      assert [%Mail.Message{body: body} = fetched] = Client.fetch(client, "1")
      assert fetched.headers["subject"] == "rendered"
      assert String.trim(body) == "from a struct"
    end

    test "append to a missing mailbox returns the server error" do
      {_user, client} = login!()
      assert {:error, {"NO", _}} = Client.append(client, "Missing", raw_message("x", "y"))
      assert {:ok, _} = Client.exec(client, Request.noop())
    end

    test "fetch accepts strings, ranges, lists and single numbers" do
      folder = uniq("Ranges")
      {_user, client} = client_with_folder(folder)
      for i <- 1..5, do: {:ok, _} = Client.append(client, folder, raw_message("m#{i}", "b#{i}"))
      assert %Mailbox{exists: 5} = Client.select(client, folder)

      subjects = fn messages -> Enum.map(messages, & &1.headers["subject"]) end

      assert subjects.(Client.fetch(client, "1:*")) == ~w(m1 m2 m3 m4 m5)
      assert subjects.(Client.fetch(client, "2:3")) == ~w(m2 m3)
      assert subjects.(Client.fetch(client, "4:*")) == ~w(m4 m5)
      assert subjects.(Client.fetch(client, "1,3,5")) == ~w(m1 m3 m5)
      assert subjects.(Client.fetch(client, [1, 4])) == ~w(m1 m4)
      assert subjects.(Client.fetch(client, 2..3)) == ~w(m2 m3)
      assert subjects.(Client.fetch(client, 5)) == ~w(m5)
      assert subjects.(Client.fetch(client)) == ["m5"]
    end

    test "fetch of a sequence number past the end returns no messages" do
      folder = uniq("PastEnd")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("only", "body"))
      Client.select(client, folder)
      assert [] = Client.fetch(client, "9")
    end

    test "fetch on an empty mailbox returns no messages" do
      folder = uniq("Empty")
      {_user, client} = client_with_folder(folder)
      Client.select(client, folder)
      assert [] = Client.fetch(client, "1:*")
    end

    test "header-only items return headers without a body" do
      folder = uniq("HeaderOnly")
      {_user, client} = client_with_folder(folder)

      {:ok, _} =
        Client.append(client, folder, raw_message("only headers", "secret body text"))

      Client.select(client, folder)

      for item <- ["BODY.PEEK[HEADER]", "BODY[HEADER]", "RFC822.HEADER"] do
        assert [%Mail.Message{} = message] = Client.fetch(client, "1", item)
        assert message.headers["subject"] == "only headers", item
        assert message.headers["from"] == "a@example.com", item
        refute inspect(message) =~ "secret body text", item
      end
    end

    test "full-message items return the body" do
      folder = uniq("FullBody")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("full", "visible body"))
      Client.select(client, folder)

      for item <- ["BODY.PEEK[]", "BODY[]", "RFC822"] do
        assert [%Mail.Message{body: body}] = Client.fetch(client, "1", item)
        assert String.trim(body) == "visible body", item
      end
    end

    test "BODY.PEEK[] does not set \\Seen, BODY[] does" do
      folder = uniq("SeenFlag")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("seen?", "body"))
      Client.select(client, folder)

      seen? = fn ->
        {:ok, [msg | _]} = Client.exec(client, Request.fetch("1", "FLAGS"))
        Enum.any?(msg[:flags], &match?({:flag_fetch, [flag: "\\Seen"]}, &1))
      end

      refute seen?.()
      Client.fetch(client, "1", "BODY.PEEK[]")
      refute seen?.()
      Client.fetch(client, "1", "BODY[]")
      assert seen?.()
    end

    @tag skip:
           "BUG: items whose reply is not a message (FLAGS, ENVELOPE, INTERNALDATE) are dropped by " <>
             "Client.fetch/3, which only keeps %Mail.Message{}; use Client.exec/2 for them"
    test "fetch of FLAGS returns something" do
      folder = uniq("FlagsOnly")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("x", "y"), ["\\Seen"])
      Client.select(client, folder)
      assert [_] = Client.fetch(client, "1", "FLAGS")
    end

    test "fetch of BODY[TEXT] does not crash and returns no message" do
      folder = uniq("TextSection")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("x", "y"))
      Client.select(client, folder)
      assert [] = Client.fetch(client, "1", "BODY.PEEK[TEXT]")
    end

    @tag skip: "BUG: Response.extract_msg_att/1 has no clause for UID, so it crashes"
    test "fetch of UID does not crash" do
      folder = uniq("UidItem")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("x", "y"))
      Client.select(client, folder)
      assert [_] = Client.fetch(client, "1", "(UID BODY.PEEK[])")
    end

    test "multiple messages keep their order and content" do
      folder = uniq("Many")
      {_user, client} = client_with_folder(folder)

      for i <- 1..25 do
        {:ok, _} =
          Client.append(client, folder, raw_message("msg #{i}", String.duplicate("x", i * 10)))
      end

      assert %Mailbox{exists: 25} = Client.select(client, folder)
      messages = Client.fetch(client, "1:*")
      assert length(messages) == 25
      assert Enum.map(messages, & &1.headers["subject"]) == for(i <- 1..25, do: "msg #{i}")

      assert Enum.map(messages, &byte_size(String.trim(&1.body))) ==
               for(i <- 1..25, do: i * 10)
    end

    test "store and expunge remove a message" do
      folder = uniq("Expunge")
      {_user, client} = client_with_folder(folder)
      for i <- 1..3, do: {:ok, _} = Client.append(client, folder, raw_message("e#{i}", "b"))
      Client.select(client, folder)

      assert {:ok, _} = Client.exec(client, Request.store("2", "+FLAGS", "(\\Deleted)"))
      assert {:ok, _} = Client.exec(client, Request.expunge())

      assert Client.fetch(client, "1:*") |> Enum.map(& &1.headers["subject"]) == ["e1", "e3"]
    end
  end

  describe "message content" do
    test "multipart message with text, html and attachments" do
      folder = uniq("Multipart")
      {_user, client} = client_with_folder(folder)
      binary = :crypto.strong_rand_bytes(5_000)
      text_file = "line one\nline two\n"

      message =
        Mail.build_multipart()
        |> Mail.put_from("sender@example.com")
        |> Mail.put_to("recipient@example.com")
        |> Mail.put_subject("With attachments")
        |> Mail.put_text("plain part")
        |> Mail.put_html("<p>html part</p>")
        |> Mail.put_attachment({"data.bin", binary})
        |> Mail.put_attachment({"notes.txt", text_file})

      assert {:ok, _} = Client.append(client, folder, message)
      Client.select(client, folder)
      assert [%Mail.Message{multipart: true} = fetched] = Client.fetch(client, "1")

      bodies = text_bodies(fetched)
      assert "plain part" in bodies
      assert "<p>html part</p>" in bodies

      attachments = Mail.get_attachments(fetched) |> Map.new()
      assert Map.keys(attachments) |> Enum.sort() == ["data.bin", "notes.txt"]
      assert attachments["data.bin"] == binary
      assert attachments["notes.txt"] == text_file
    end

    test "header-only fetch of a multipart message has no parts" do
      folder = uniq("MultipartHeader")
      {_user, client} = client_with_folder(folder)

      message =
        Mail.build_multipart()
        |> Mail.put_subject("big")
        |> Mail.put_text("t")
        |> Mail.put_attachment({"a.bin", :crypto.strong_rand_bytes(2_000)})

      {:ok, _} = Client.append(client, folder, message)
      Client.select(client, folder)

      assert [%Mail.Message{} = fetched] = Client.fetch(client, "1", "BODY.PEEK[HEADER]")
      assert fetched.headers["subject"] == "big"
      assert fetched.parts == []
    end

    test "ISO-8859-1 quoted-printable body is decoded to the original bytes" do
      folder = uniq("Latin1")
      {_user, client} = client_with_folder(folder)

      raw =
        "Subject: =?ISO-8859-1?Q?na=EFve?=\r\n" <>
          "MIME-Version: 1.0\r\n" <>
          "Content-Type: text/plain; charset=ISO-8859-1\r\n" <>
          "Content-Transfer-Encoding: quoted-printable\r\n\r\n" <>
          "na=EFve cr=E8me\r\n"

      {:ok, _} = Client.append(client, folder, raw)
      Client.select(client, folder)
      assert [%Mail.Message{} = fetched] = Client.fetch(client, "1")

      # Blop (via Mail) decodes the transfer encoding; converting the charset is up to the caller
      assert :unicode.characters_to_binary(String.trim(fetched.body), :latin1) ==
               "naïve crème"

      assert fetched.headers["content-type"] == ["text/plain", {"charset", "ISO-8859-1"}]
    end

    test "UTF-8 base64 body round trips" do
      folder = uniq("Utf8Body")
      {_user, client} = client_with_folder(folder)

      raw =
        "Subject: utf8\r\nMIME-Version: 1.0\r\n" <>
          "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" <>
          Base.encode64("héllo 世界 🎉") <> "\r\n"

      {:ok, _} = Client.append(client, folder, raw)
      Client.select(client, folder)
      assert [%Mail.Message{body: body}] = Client.fetch(client, "1")
      assert String.trim(body) == "héllo 世界 🎉"
    end

    test "8bit UTF-8 body and raw non-ASCII bytes survive append and fetch" do
      folder = uniq("Utf8Raw")
      {_user, client} = client_with_folder(folder)

      raw =
        "Subject: raw\r\nMIME-Version: 1.0\r\n" <>
          "Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n" <>
          "naïve – 世界\r\n"

      {:ok, _} = Client.append(client, folder, raw)
      Client.select(client, folder)
      assert [%Mail.Message{body: body}] = Client.fetch(client, "1")
      assert String.trim(body) == "naïve – 世界"
    end
  end

  describe "large messages" do
    @tag timeout: 60_000
    test "a message of 1 MB spanning many reads is fetched intact" do
      folder = uniq("Large")
      {_user, client} = client_with_folder(folder)
      payload = :crypto.strong_rand_bytes(1_000_000)

      message =
        Mail.build_multipart()
        |> Mail.put_subject("large")
        |> Mail.put_text("see attachment")
        |> Mail.put_attachment({"large.bin", payload})

      assert {:ok, _} = Client.append(client, folder, message)
      assert %Mailbox{exists: 1} = Client.select(client, folder)

      assert [%Mail.Message{} = fetched] = Client.fetch(client, "1")
      assert fetched.headers["subject"] == "large"
      assert [{"large.bin", ^payload}] = Mail.get_attachments(fetched)

      # the connection is still in sync afterwards
      assert {:ok, _} = Client.exec(client, Request.noop())
    end

    @tag timeout: 60_000
    test "a large text body without attachments" do
      folder = uniq("LargeText")
      {_user, client} = client_with_folder(folder)
      body = String.duplicate("The quick brown fox jumps over the lazy dog.\r\n", 20_000)

      assert {:ok, _} = Client.append(client, folder, "Subject: text\r\n\r\n" <> body)
      Client.select(client, folder)
      assert [%Mail.Message{body: fetched}] = Client.fetch(client, "1")
      assert byte_size(fetched) >= byte_size(body) - 2
      assert String.starts_with?(fetched, "The quick brown fox")
    end

    test "a message whose text contains a line that looks like a tagged reply" do
      folder = uniq("Lookalike")
      {_user, client} = client_with_folder(folder)
      body = "EX1 OK fake\r\nEX2 OK fake\r\nnot a reply"
      {:ok, _} = Client.append(client, folder, "Subject: tricky\r\n\r\n" <> body)
      Client.select(client, folder)
      assert [%Mail.Message{body: fetched}] = Client.fetch(client, "1")
      assert fetched =~ "not a reply"
      assert {:ok, _} = Client.exec(client, Request.noop())
    end
  end

  describe "idle" do
    defp idle_with(trigger) do
      mailbox = uniq("Idle")
      {user, client} = client_with_folder(mailbox)
      Client.select(client, mailbox)

      task =
        Task.async(fn ->
          Process.sleep(100)
          {:ok, other} = connect()
          :ok = Client.login(other, user, "pass")
          Client.select(other, mailbox) || Client.list(other)
          trigger.(other, mailbox)
        end)

      result = Client.idle(client)
      Task.await(task, 10_000)
      {client, result}
    end

    test "returns the EXISTS update caused by a second client" do
      {client, {:ok, responses}} =
        idle_with(fn other, mailbox ->
          {:ok, _} = Client.append(other, mailbox, raw_message("wake", "up"))
        end)

      assert {"EXISTS", 1} in responses

      # the idle connection is usable afterwards and sees the new message
      Client.select(client, Client.info(client, :selected_mailbox).name)
      assert [%Mail.Message{headers: %{"subject" => "wake"}}] = Client.fetch(client, "1")
    end

    test "returns an EXPUNGE update when a second client deletes a message" do
      mailbox = uniq("IdleExpunge")
      {user, client} = client_with_folder(mailbox)
      {:ok, _} = Client.append(client, mailbox, raw_message("gone", "soon"))
      Client.select(client, mailbox)

      task =
        Task.async(fn ->
          Process.sleep(100)
          {:ok, other} = connect()
          :ok = Client.login(other, user, "pass")
          Client.list(other)
          Client.select(other, mailbox)
          {:ok, _} = Client.exec(other, Request.store("1", "+FLAGS", "(\\Deleted)"))
          {:ok, _} = Client.exec(other, Request.expunge())
        end)

      assert {:ok, responses} = Client.idle(client)
      Task.await(task, 10_000)
      assert inspect(responses) =~ "EXPUNGE"
    end

    test "can be repeated on the same connection" do
      mailbox = uniq("IdleTwice")
      {user, client} = client_with_folder(mailbox)
      Client.select(client, mailbox)

      for n <- 1..2 do
        task =
          Task.async(fn ->
            Process.sleep(100)
            {:ok, other} = connect()
            :ok = Client.login(other, user, "pass")
            {:ok, _} = Client.append(other, mailbox, raw_message("n#{n}", "b"))
          end)

        assert {:ok, responses} = Client.idle(client)
        Task.await(task, 10_000)
        assert {"EXISTS", n} in responses
      end
    end
  end

  describe "watcher" do
    test "reports mail that arrives and is deleted, every time" do
      {user, client} = login!()
      options = [host: @host, port: @port, login: {user, "pass"}] ++ @conn_opts

      start_supervised!({Blop.Watcher, client: options, notify: self(), idle_timeout: 300})
      assert_receive {:blop, :connected, "INBOX", %Mailbox{exists: 0}}, 5_000

      for n <- 1..3 do
        # long enough for IDLE to have been renewed
        Process.sleep(400)
        {:ok, _} = Client.append(client, "INBOX", raw_message("n#{n}", "b"))
        assert_receive {:blop, :updated, "INBOX", [_ | _] = updates}, 5_000
        assert {"EXISTS", n} in updates
      end

      Client.list(client)
      %Mailbox{exists: 3} = Client.select(client, "INBOX")
      {:ok, _} = Client.exec(client, Request.store(1, "+FLAGS", "(\\Deleted)"))
      {:ok, _} = Client.exec(client, Request.expunge())
      assert eventually_expunged?()
      refute_received {:blop, :disconnected, _, _}
    end

    defp eventually_expunged? do
      receive do
        {:blop, :updated, "INBOX", updates} -> {"EXPUNGE", 1} in updates or eventually_expunged?()
      after
        5_000 -> false
      end
    end
  end

  describe "timeouts and closed connections (scripted server)" do
    test "a server that never sends the greeting times out" do
      {port, _} = fake_server(fn _socket -> Process.sleep(1_000) end)

      capture_log(fn ->
        assert {:error, :timeout} =
                 Client.new([host: @host, port: port, timeout: 200] ++ @conn_opts)
      end)
    end

    test "a server that closes right away returns :closed" do
      {port, _} = fake_server(fn _socket -> :ok end)

      capture_log(fn ->
        assert {:error, :closed} =
                 Client.new([host: @host, port: port, timeout: 2_000] ++ @conn_opts)
      end)
    end

    test "a server that stops answering a command times out and the client closes" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, _login} = :gen_tcp.recv(socket, 0, 5_000)
          Process.sleep(1_000)
        end)

      {:ok, client} = Client.new([host: @host, port: port, timeout: 200] ++ @conn_opts)

      capture_log(fn ->
        assert {:error, :timeout} = Client.login(client, "u", "p")
        refute Client.info(client).logged_in
        assert {:error, _} = Client.exec(client, Request.noop())
      end)
    end

    test "a login that times out via :login fails new/1" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, _} = :gen_tcp.recv(socket, 0, 5_000)
          Process.sleep(1_000)
        end)

      capture_log(fn ->
        assert {:error, :timeout} =
                 Client.new(
                   [host: @host, port: port, timeout: 200, login: {"u", "p"}] ++ @conn_opts
                 )
      end)
    end

    test "idle fails with :timeout when the server never sends the continuation" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, login} = :gen_tcp.recv(socket, 0, 5_000)
          :gen_tcp.send(socket, "#{tag_of(login)} OK LOGIN completed.\r\n")
          {:ok, _idle} = :gen_tcp.recv(socket, 0, 5_000)
          Process.sleep(1_000)
        end)

      {:ok, client} = Client.new([host: @host, port: port, timeout: 200] ++ @conn_opts)
      :ok = Client.login(client, "u", "p")

      capture_log(fn ->
        assert {:error, :timeout} = Client.idle(client)
      end)
    end

    test "append fails with :timeout when the server never sends the continuation" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, login} = :gen_tcp.recv(socket, 0, 5_000)
          :gen_tcp.send(socket, "#{tag_of(login)} OK LOGIN completed.\r\n")
          {:ok, _append} = :gen_tcp.recv(socket, 0, 5_000)
          Process.sleep(1_000)
        end)

      {:ok, client} = Client.new([host: @host, port: port, timeout: 200] ++ @conn_opts)
      :ok = Client.login(client, "u", "p")

      capture_log(fn ->
        assert {:error, :timeout} = Client.append(client, "INBOX", "Subject: x\r\n\r\ny")
      end)
    end

    test "a tagged reply split across reads is reassembled" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, login} = :gen_tcp.recv(socket, 0, 5_000)
          tag = tag_of(login)
          :gen_tcp.send(socket, "* CAPABILITY IMAP4rev1\r\n#{String.slice(tag, 0, 2)}")
          Process.sleep(100)
          :gen_tcp.send(socket, String.slice(tag, 2..-1//1) <> " OK")
          Process.sleep(100)
          :gen_tcp.send(socket, " LOGIN completed.\r")
          Process.sleep(100)
          :gen_tcp.send(socket, "\n")
          Process.sleep(200)
        end)

      {:ok, client} = Client.new([host: @host, port: port, timeout: 2_000] ++ @conn_opts)
      assert :ok = Client.login(client, "u", "p")
      assert Client.info(client).logged_in
    end

    test "a tagged rejection split across reads is reported as a rejection" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, login} = :gen_tcp.recv(socket, 0, 5_000)
          tag = tag_of(login)
          :gen_tcp.send(socket, "#{tag} N")
          Process.sleep(100)
          :gen_tcp.send(socket, "O bad creds\r\n")
          Process.sleep(200)
        end)

      {:ok, client} = Client.new([host: @host, port: port, timeout: 2_000] ++ @conn_opts)

      capture_log(fn ->
        assert {:error, {"NO", ["bad creds"]}} = Client.login(client, "u", "p")
      end)
    end

    test "the server dropping the connection mid-reply returns :closed" do
      {port, _} =
        fake_server(fn socket ->
          :gen_tcp.send(socket, "* OK ready\r\n")
          {:ok, _} = :gen_tcp.recv(socket, 0, 5_000)
          :gen_tcp.send(socket, "* CAPABILITY IMAP4rev1\r\n")
        end)

      {:ok, client} = Client.new([host: @host, port: port, timeout: 2_000] ++ @conn_opts)

      capture_log(fn ->
        assert {:error, :closed} = Client.login(client, "u", "p")
      end)
    end

    test ":infinity timeout is accepted" do
      assert {:ok, client} = connect(@port, timeout: :infinity)
      assert Client.info(client, :timeout) == :infinity
    end
  end

  describe "after the connection is closed" do
    test "logout closes the connection and later commands return {:error, :closed}" do
      {_user, client} = login!()
      Client.list(client)

      capture_log(fn ->
        assert {:ok, _} = Client.exec(client, Request.logout())

        assert {:error, :closed} = Client.list(client)
        assert {:error, :closed} = Client.exec(client, Request.noop())
        assert {:error, :closed} = Client.select(client, "INBOX")
        assert {:error, :closed} = Client.create(client, "Late")
        assert {:error, :closed} = Client.append(client, "INBOX", "Subject: x\r\n\r\ny")
        assert {:error, :closed} = Client.idle(client)
      end)
    end

    test "a failed list after the close keeps the old mailbox list" do
      {_user, client} = login!()
      mailboxes = Client.list(client)
      assert [_ | _] = mailboxes

      capture_log(fn ->
        {:ok, _} = Client.exec(client, Request.logout())
        assert {:error, :closed} = Client.list(client)
      end)

      assert Client.info(client, :mailboxes) == mailboxes
    end

    test "other clients are not affected by one client's closed connection" do
      {_user, one} = login!()
      {_user, two} = login!()

      capture_log(fn ->
        {:ok, _} = Client.exec(one, Request.logout())
        assert {:error, :closed} = Client.list(one)
      end)

      assert [_ | _] = Client.list(two)
    end
  end

  describe "exec" do
    test "capability, noop, status and search replies" do
      folder = uniq("ExecMisc")
      {_user, client} = client_with_folder(folder)
      {:ok, _} = Client.append(client, folder, raw_message("a", "b"))
      {:ok, _} = Client.append(client, folder, raw_message("c", "d"), ["\\Seen"])

      assert {:ok, caps} = Client.exec(client, Request.capability())
      assert {:capability, list} = List.keyfind(caps, :capability, 0)
      assert inspect(list) =~ "IMAP4rev1"

      assert {:ok, [{_tag, _}]} = Client.exec(client, Request.noop())

      Client.select(client, folder)

      capture_io_unmatched(fn ->
        assert {:ok, search} = Client.exec(client, Request.search("UNSEEN"))
        assert inspect(search) =~ "SEARCH"

        assert {:ok, status} = Client.exec(client, Request.status("#{folder} (MESSAGES UNSEEN)"))
        assert inspect(status) =~ "STATUS"
      end)
    end

    test "a BAD reply is returned as an error" do
      {_user, client} = login!()
      assert {:error, {"BAD", _}} = Client.exec(client, %Request{command: "NOTACOMMAND"})
      assert {:ok, _} = Client.exec(client, Request.noop())
    end

    test "rename and delete" do
      folder = uniq("RenameMe")
      {_user, client} = client_with_folder(folder)
      renamed = uniq("Renamed")
      assert {:ok, _} = Client.exec(client, Request.rename(folder, renamed))
      assert renamed in Enum.map(Client.list(client), & &1.name)
      assert {:ok, _} = Client.exec(client, Request.delete(renamed))
      refute renamed in Enum.map(Client.list(client), & &1.name)
    end

    test "chosen headers, the date and the structure can be fetched with exec" do
      {_user, client} = login!()
      Client.list(client)
      message = raw_message("chosen", "b")
      date = " 7-Jul-2026 02:44:25 +0000"
      {:ok, _} = Client.append(client, "INBOX", message, [], date)
      Client.select(client, "INBOX")

      items = "(INTERNALDATE BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (SUBJECT)])"
      assert {:ok, [fetched | _]} = Client.exec(client, Request.fetch(1, items))
      # GreenMail sends 07 and not a space before the 7
      assert {"07", "Jul", "2026", _, _} = fetched[:internal_date]
      assert fetched[:body_structure]
      assert %Mail.Message{headers: headers} = List.last(fetched)
      assert headers == %{"subject" => "chosen"}
    end

    test "the subject in an ENVELOPE may have quotes and backslashes" do
      {_user, client} = login!()
      Client.list(client)
      subject = "Re: \"hello\" C:\\dir"
      {:ok, _} = Client.append(client, "INBOX", raw_message(subject, "b"))
      Client.select(client, "INBOX")

      assert {:ok, [[envelope: envelope] | _]} = Client.exec(client, Request.fetch(1, "ENVELOPE"))
      assert envelope[:env_subject] == [subject]
    end

    test "a refusal with non-ASCII text is returned like any other" do
      {_user, client} = login!()
      name = "&AOk-" <> uniq("dup")
      :ok = Client.create(client, name)

      # GreenMail echoes the folder name as Latin-1
      assert {:error, {"NO", [text]}} = Client.create(client, name)
      assert text =~ "already exists"
      assert {:ok, _} = Client.exec(client, Request.noop())
    end

    defp capture_io_unmatched(fun) do
      ExUnit.CaptureIO.capture_io(fun)
    end
  end
end
