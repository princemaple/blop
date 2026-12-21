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
end
