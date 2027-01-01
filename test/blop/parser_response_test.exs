defmodule Blop.ParserResponseTest do
  use ExUnit.Case

  alias Blop.{Parser, Response}

  test "literal keeps bytes above 127 unchanged" do
    body = "Subject: x\r\n\r\nnaïve 世界\r\n"
    reply = "* 1 FETCH (BODY[] {#{byte_size(body)}}\r\n#{body})\r\nEX1 OK done\r\n"

    assert {:ok, [fetched, _tagged]} = reply |> Parser.parse() |> Response.extract()
    assert [%Mail.Message{body: text}] = List.flatten([fetched])
    assert String.trim(text) == "naïve 世界"
  end

  test "chosen header fields are read" do
    header = "Subject: a\r\n\r\n"

    for section <- ["HEADER", "HEADER.FIELDS (SUBJECT)", "HEADER.FIELDS.NOT (TO CC)"] do
      reply =
        "* 1 FETCH (BODY[#{section}] {#{byte_size(header)}}\r\n#{header})\r\nEX1 OK done\r\n"

      assert {:ok, [[%Mail.Message{headers: %{"subject" => "a"}}], _tagged]} =
               reply |> Parser.parse() |> Response.extract()
    end
  end

  defp fetched(item) do
    reply = "* 1 FETCH (#{item})\r\nEX1 OK done\r\n"
    assert {:ok, [items, _tagged]} = reply |> Parser.parse() |> Response.extract()
    items
  end

  defp literal(data), do: "{#{byte_size(data)}}\r\n#{data}"

  test "content may be missing, quoted or a part of the whole" do
    empty = %Mail.Message{headers: %{}, body: ""}

    for item <- ["BODY[]", "BODY[HEADER.FIELDS (X)]", "RFC822", "RFC822.HEADER"],
        value <- ["NIL", ~s|""|] do
      assert [%Mail.Message{} = message] = fetched("#{item} #{value}")
      assert {message.headers, message.body} == {empty.headers, empty.body}
    end

    assert fetched(~s|BODY[TEXT] "abc"|) == [{:body_section, "TEXT", "abc"}]
    assert fetched("BODY[1] NIL") == [{:body_section, "1", ""}]
    assert fetched("RFC822.TEXT " <> literal("abc")) == [{:body_section, "TEXT", "abc"}]

    # a piece that need not start at the headers is not a message
    assert fetched("BODY[]<0> " <> literal("abc")) == [{:body_section, "<0>", "abc"}]
    assert fetched(~s|BODY[1]<5> "abc"|) == [{:body_section, "1<5>", "abc"}]
  end

  test "item names may be in lower case" do
    assert [{:body_structure, _}] =
             fetched(~s|bodystructure ("TEXT" "PLAIN" NIL NIL NIL "7BIT" 5 1)|)

    assert [internal_date: {"7", "Jul", "1996", _, _}] =
             fetched(~s|internaldate " 7-Jul-1996 02:44:25 -0700"|)

    assert [{:flags, [_]}, {:uid, 7}, {:size, 3}] =
             fetched("flags (\\Seen) uid 7 rfc822.size 3")

    assert [%Mail.Message{}] = fetched(~s|body[header.fields (x)] ""|)
  end

  test "only the headers that cannot be read are left out of a message" do
    for bad <- [
          "Date: garbage",
          "Date: ",
          "no colon",
          "From x@y Mon Jan 1",
          "X-Word: =?UTF-8?X?abc?=",
          "Date: garbage\r\n folded"
        ],
        {before, later} <- [{"", "\r\n"}, {"To: b@example.com\r\n", "\r\n"}] do
      raw = "#{before}#{bad}#{later}Subject: 你好\r\nX-Long: a\r\n b\r\n\r\nBody 世界"

      assert [%Mail.Message{headers: headers, body: "Body 世界"}] =
               fetched("BODY[] " <> literal(raw))

      assert headers["subject"] == "你好"
      assert headers["x-long"] =~ "b"
      assert Map.has_key?(headers, "to") == (before != "")
      refute Map.has_key?(headers, "date")
    end
  end

  test "one bad message does not lose the others" do
    replies =
      for {date, n} <- [{"Fri, 01 Jan 2027 00:00:00 +0000", 1}, {"garbage", 2}, {"", 3}] do
        "* #{n} FETCH (BODY[] #{literal("Subject: #{n}\r\nDate: #{date}\r\n\r\nb")})\r\n"
      end

    reply = Enum.join(replies) <> "EX1 OK done\r\n"
    assert {:ok, messages} = reply |> Parser.parse() |> Response.extract()

    assert ["1", "2", "3"] ==
             for(
               %Mail.Message{headers: headers} <- List.flatten(messages),
               do: headers["subject"]
             )
  end

  test "a part with headers that cannot be read leaves the body as it was sent" do
    body = "--x\r\nDate: garbage\r\nContent-Type: text/plain\r\n\r\nhi 世界\r\n--x--\r\n"
    raw = "Subject: a\r\nContent-Type: multipart/mixed; boundary=\"x\"\r\n\r\n" <> body

    assert [%Mail.Message{headers: %{"subject" => "a"}, body: ^body}] =
             fetched("BODY[] " <> literal(raw))
  end

  test "a small message does not keep the whole reply in memory" do
    big = literal(:binary.copy("x", 1_000_000))

    assert [%Mail.Message{body: body}, {:body_section, "1", part} | _] =
             fetched(
               "BODY[] #{literal("Subject: a\r\n\r\n" <> :binary.copy("b", 300))} " <>
                 "BODY[1] #{literal(:binary.copy("p", 300))} BODY[2] #{big}"
             )

    assert :binary.referenced_byte_size(body) < 1_000
    assert :binary.referenced_byte_size(part) < 1_000
  end

  test "an INTERNALDATE has a space before a day with one digit" do
    for {sent, day} <- [{" 7", "7"}, {"17", "17"}] do
      reply =
        ~s|* 1 FETCH (INTERNALDATE "#{sent}-Jul-1996 02:44:25 -0700")| <> "\r\nEX1 OK done\r\n"

      assert {:ok, [[internal_date: {^day, "Jul", "1996", "02:44:25", "-0700"}], _tagged]} =
               reply |> Parser.parse() |> Response.extract()
    end
  end

  test "a BODYSTRUCTURE can be fetched along with other items" do
    text = ~S|("TEXT" "PLAIN" ("CHARSET" "utf-8") NIL NIL "7BIT" 5 1)|
    pdf = ~S|("APPLICATION" "PDF" NIL NIL NIL "BASE64" 5)|
    nested = ~s|((#{text}#{text} "ALTERNATIVE")#{pdf} "MIXED")|

    for structure <- [text, pdf, nested], item <- ["BODY", "BODYSTRUCTURE"] do
      reply = "* 1 FETCH (RFC822.SIZE 9 #{item} #{structure})\r\nEX1 OK done\r\n"

      assert {:ok, [[{:size, 9}, {:body_structure, _}], _tagged]} =
               reply |> Parser.parse() |> Response.extract()
    end
  end

  test "escaped quotes and backslashes in quoted strings are read" do
    quoted = ~S|"Re: \"hello\" C:\\dir\\"|
    plain = "Re: \"hello\" C:\\dir\\"

    envelope = ~s|("date" #{quoted} ((#{quoted} NIL "a" "b.c")) NIL NIL NIL NIL NIL NIL "<i>")|
    reply = "* 1 FETCH (ENVELOPE #{envelope})\r\nEX1 OK done\r\n"

    assert {:ok, [[{:envelope, fields}], _tagged]} =
             reply |> Parser.parse() |> Response.extract()

    assert fields[:env_subject] == [plain]
    assert inspect(fields[:env_from]) =~ inspect(plain)

    reply = ~S|* LIST () "\\" "a\"b"| <> "\r\n* LIST () \"/\" \"\"\r\nEX1 OK done\r\n"

    assert {:ok, [{:mailbox, ~S|a"b|, "\\", []}, {:mailbox, "", "/", []}, _tagged]} =
             reply |> Parser.parse() |> Response.extract()
  end

  test "extract returns an error for a reply the grammar rejects" do
    reply = "EX1 UNHEARD OF\r\n"

    assert {:error, {:parse_error, _reason, "UNHEARD OF\r\n"}} =
             reply |> Parser.parse() |> Response.extract()
  end

  describe "non-UTF-8 bytes in a message" do
    @gbk <<0xB2, 0xE2, 0xCA, 0xD4>>

    defp fetch(raw) do
      reply = "* 1 FETCH (BODY[] {#{byte_size(raw)}}\r\n#{raw})\r\nEX1 OK done\r\n"
      {:ok, [fetched, _tagged]} = reply |> Parser.parse() |> Response.extract()
      [%Mail.Message{} = message] = List.flatten([fetched])
      message
    end

    test "a raw header does not raise and the body keeps its bytes" do
      message =
        fetch(
          "From: " <>
            @gbk <>
            " <a@b.com>\r\nSubject: " <>
            @gbk <>
            "\r\n" <>
            "Content-Type: text/plain; charset=gb2312\r\n\r\n" <> @gbk <> "\r\n"
        )

      assert String.valid?(message.headers["subject"])
      assert String.trim(message.body) == @gbk
    end

    test "the header bytes can be recovered from the returned string" do
      message = fetch("Subject: " <> @gbk <> "\r\n\r\nbody\r\n")

      assert :unicode.characters_to_binary(message.headers["subject"], :utf8, :latin1) == @gbk
    end

    test "a raw header inside a multipart part does not raise" do
      message =
        fetch(
          "Subject: hi\r\nContent-Type: multipart/mixed; boundary=XX\r\n\r\n--XX\r\n" <>
            "Content-Disposition: attachment; filename=\"" <>
            @gbk <> ".txt\"\r\n\r\nx\r\n--XX--\r\n"
        )

      assert message.multipart
      assert [%Mail.Message{}] = message.parts
    end

    test "valid UTF-8 headers are returned unchanged" do
      message = fetch("Subject: naïve 世界\r\n\r\nbody\r\n")

      assert message.headers["subject"] == "naïve 世界"
    end
  end

  describe "BODY sections" do
    defp section_reply(section, body) do
      "* 1 FETCH (BODY[#{section}] {#{byte_size(body)}}\r\n#{body})\r\nEX1 OK done\r\n"
    end

    defp extract!(reply) do
      {:ok, [fetched, _tagged]} = reply |> Parser.parse() |> Response.extract()
      fetched
    end

    test "a part or TEXT literal is returned as raw bytes" do
      pdf = <<"%PDF", 1, 255, 13, 10, "JVBERi0=">>

      for section <- ["1", "1.2", "2.1.3", "TEXT", "2.TEXT"] do
        assert [{:body_section, ^section, ^pdf}] = extract!(section_reply(section, pdf))
      end
    end

    test "a part body that is not a message does not raise" do
      assert [{:body_section, "2", "JVBERi0="}] = extract!(section_reply("2", "JVBERi0="))
    end

    test "HEADER, MIME and the empty section are still parsed as messages" do
      headers = "Subject: x\r\nContent-Type: text/plain\r\n\r\n"

      for section <- ["HEADER", "2.MIME", "1.HEADER"] do
        assert [%Mail.Message{headers: %{"subject" => "x"}}] =
                 extract!(section_reply(section, headers))
      end

      assert [%Mail.Message{}] = extract!(section_reply("", "Subject: x\r\n\r\nbody\r\n"))
    end
  end
end
