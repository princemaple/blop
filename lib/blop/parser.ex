defmodule Blop.Parser do
  @moduledoc false

  @external_resource "priv/imap.abnf"

  use AbnfParsec,
    abnf_file: "priv/imap.abnf",
    parse: :response,
    private: true,
    transform: %{
      "text" => {:reduce, {IO, :iodata_to_binary, []}},
      "atom" => {:reduce, {List, :to_string, []}},
      "tag" => {:reduce, {List, :to_string, []}},
      "mailbox" => {:reduce, {IO, :iodata_to_binary, []}},
      "date-year" => {:reduce, {List, :to_string, []}},
      "date-day" => {:reduce, {List, :to_string, []}},
      "time" => {:reduce, {List, :to_string, []}},
      "zone" => {:reduce, {List, :to_string, []}},
      "quoted" => {:reduce, {IO, :iodata_to_binary, []}},
      "astring" => {:reduce, {IO, :iodata_to_binary, []}}
    },
    unbox: [
      "TEXT-CHAR",
      "ATOM-CHAR",
      "ASTRING-CHAR",
      "QUOTED-CHAR",
      "astring",
      "nstring",
      "string",
      "resp-text-code",
      "text",
      "quoted",
      "digit-nz",
      "CHAR8",
      "nil"
    ],
    unwrap: [
      "flag",
      "atom",
      "mailbox",
      "number",
      "date-year",
      "date-month",
      "date-day",
      "time",
      "zone"
    ],
    skip: ["nz-number", "number", "literal", "TEXT-CHAR", "QUOTED-CHAR"],
    ignore: ["SP", "CRLF", "DQUOTE"]

  # The RFC allows only ASCII here, but servers send status texts and names in other encodings.
  # It matches a byte, so the text is returned as it was sent.
  defparsecp :text_char,
             ascii_char([{:not, 0}, {:not, ?\r}, {:not, ?\n}])
             |> reduce({:erlang, :list_to_binary, []})

  # A quote or a backslash is sent with a backslash before it, which is not part of the text.
  defparsecp :quoted_char,
             choice([
               ignore(string("\\")) |> ascii_char([?", ?\\]),
               ascii_char([{:not, 0}, {:not, ?\r}, {:not, ?\n}, {:not, ?"}, {:not, ?\\}])
             ])
             |> reduce({:erlang, :list_to_binary, []})

  defparsecp :number,
             integer(min: 1) |> unwrap_and_tag(:number)

  defparsecp :nz_number,
             integer(min: 1) |> unwrap_and_tag(:nz_number)

  # The data is cut out in one piece, because it can be a large message. It is copied, so that a
  # small one which is kept does not keep the whole reply in memory.
  defparsecp :literal,
             ignore(string("{"))
             |> parsec(:number)
             |> ignore(string("}\r\n"))
             |> post_traverse({:take_literal, []})
             |> tag(:literal)

  defp take_literal(rest, [number: size], context, _line, _offset) do
    if byte_size(rest) >= size do
      {data, rest} = :erlang.split_binary(rest, size)
      {rest, [:binary.copy(data), {:number, size}], context}
    else
      {:error, "expected #{size} bytes of data"}
    end
  end
end
