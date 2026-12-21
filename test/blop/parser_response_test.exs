defmodule Blop.ParserResponseTest do
  use ExUnit.Case

  alias Blop.{Parser, Response}

  test "literal keeps bytes above 127 unchanged" do
    body = "Subject: x\r\n\r\nnaïve 世界\r\n"
    reply = "* 1 FETCH (BODY[] {#{byte_size(body)}}\r\n#{body})\r\nEX1 OK done\r\n"

    assert {:ok, [fetched, _tagged]} = reply |> Parser.response() |> Response.extract()
    assert [%Mail.Message{body: text}] = List.flatten([fetched])
    assert String.trim(text) == "naïve 世界"
  end

  test "extract returns an error for a reply the grammar rejects" do
    reply = "EX1 NO failed " <> <<233>> <> "\r\n"

    assert {:error, {:parse_error, _reason, ^reply}} =
             reply |> Parser.response() |> Response.extract()
  end

  describe "non-UTF-8 bytes in a message" do
    @gbk <<0xB2, 0xE2, 0xCA, 0xD4>>

    defp fetch(raw) do
      reply = "* 1 FETCH (BODY[] {#{byte_size(raw)}}\r\n#{raw})\r\nEX1 OK done\r\n"
      {:ok, [fetched, _tagged]} = reply |> Parser.response() |> Response.extract()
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
end
