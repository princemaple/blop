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
