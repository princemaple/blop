defmodule Blop.Response do
  @moduledoc ~S"""
  Extract response info returned by the IMAP server and convert them to a structured format

  A `BODY[<n>]` or `BODY[TEXT]` literal is a piece of a message, not a message, and is returned as
  `{:body_section, section, bytes}` with the bytes untouched.
  """

  def extract({:ok, [response: response], "", _, _, _}) do
    extract(response)
  catch
    {:error, {rejection, error}} ->
      {:error, {rejection, error}}
  end

  # e.g. a kind of response that the ABNF grammar does not have
  def extract({:error, reason, rest, _, _, _}) do
    {:error, {:parse_error, reason, rest}}
  end

  def extract(parts) do
    {:ok, Enum.map(parts, &extract_message_data/1)}
  end

  defp extract_message_data({:response_data, ["*", {:capability_data, ["CAPABILITY" | caps]}]}) do
    {:capability, Enum.map(caps, fn {:capability, capability} -> capability end)}
  end

  defp extract_message_data(
         {:response_data, ["*", {:mailbox_data, [{:number, number}, property]}]}
       ) do
    {property, number}
  end

  defp extract_message_data(
         {:response_data, ["*", {:mailbox_data, ["FLAGS", {:flag_list, flags}]}]}
       ) do
    {:flags, Enum.reject(flags, &is_binary/1)}
  end

  # For LIST and LSUB responses with empty flags
  defp extract_message_data(
         {:response_data,
          [
            "*",
            {:mailbox_data,
             [
               command,
               {:mailbox_list, ["(", ")", delimiter, {:mailbox, name}]}
             ]}
          ]}
       )
       when command in ["LIST", "LSUB"] do
    {:mailbox, name, delimiter, []}
  end

  # For LIST and LSUB responses
  defp extract_message_data(
         {:response_data,
          [
            "*",
            {:mailbox_data,
             [
               command,
               {:mailbox_list, ["(", {:mbx_list_flags, flags}, ")", delimiter, {:mailbox, name}]}
             ]}
          ]}
       )
       when command in ["LIST", "LSUB"] do
    {:mailbox, name, delimiter, extract_mbx_flags(flags)}
  end

  defp extract_message_data(
         {:response_data, ["*", {:resp_cond_state, ["OK", {:resp_text, message}]}]}
       ) do
    message
  end

  defp extract_message_data(
         {:response_data, ["*", {:message_data, [{:nz_number, number}, "EXPUNGE"]}]}
       ) do
    {"EXPUNGE", number}
  end

  # For FETCH response
  defp extract_message_data(
         {:response_data,
          [
            "*",
            {:message_data, [_index, "FETCH", {:msg_att, msg_atts}]}
          ]}
       ) do
    msg_atts
    |> Enum.reject(&(&1 in ~w|( )|))
    |> Enum.map(fn
      {:msg_att_static, msg_att_static} ->
        msg_att_static

      {:msg_att_dynamic, msg_att_dynamic} ->
        msg_att_dynamic
    end)
    |> Enum.map(&extract_msg_att/1)
  end

  defp extract_message_data(
         {:response_done,
          [response_tagged: [tag, resp_cond_state: ["OK", {:resp_text, message}]]]}
       ) do
    {tag, message}
  end

  defp extract_message_data(
         {:response_done,
          [response_tagged: [_tag, resp_cond_state: [rejection, {:resp_text, error}]]]}
       )
       when rejection in ["NO", "BAD"] do
    throw({:error, {rejection, error}})
  end

  defp extract_message_data(other) do
    IO.inspect(other, label: "UNMATCHED RESPONSE DATA")
    other
  end

  # the names of the items come in the case the server used
  defp extract_msg_att([name | rest]) when is_binary(name) do
    extract_msg_att(String.upcase(name), rest)
  end

  defp extract_msg_att(other), do: {:unknown, other}

  defp extract_msg_att("RFC822", [value]), do: value |> bytes() |> parse_message()

  defp extract_msg_att("RFC822", [suffix, value]) do
    case String.upcase(suffix) do
      ".HEADER" -> value |> bytes() |> parse_message()
      ".TEXT" -> {:body_section, "TEXT", bytes(value)}
    end
  end

  defp extract_msg_att("BODY", [{:section, _} = section, value]) do
    name = section_name(section)

    if Regex.match?(~r/\A(\d+(\.\d+)*(\.TEXT)?|TEXT)\z/i, name) do
      {:body_section, name, bytes(value)}
    else
      value |> bytes() |> parse_message()
    end
  end

  # BODY[]<0>, a piece of the content from the given byte on
  defp extract_msg_att("BODY", [{:section, _} = section, "<", {:number, start}, ">", value]) do
    {:body_section, "#{section_name(section)}<#{start}>", bytes(value)}
  end

  # `Blop.Client.fetch_structure/2` has a better form of it
  defp extract_msg_att("BODY", [{:body, body}]), do: {:body_structure, body}
  defp extract_msg_att("BODY", [_structure, {:body, body}]), do: {:body_structure, body}

  defp extract_msg_att("FLAGS", flags) do
    {:flags, Enum.reject(flags, &(&1 in ~w|( )|))}
  end

  defp extract_msg_att("UID", [{:uniqueid, [nz_number: number]}]) do
    {:uid, number}
  end

  defp extract_msg_att("RFC822.SIZE", [{:number, number}]) do
    {:size, number}
  end

  defp extract_msg_att("INTERNALDATE", [
         {:date_time,
          [
            date_text: [
              {:date_day, date},
              "-",
              {:date_month, month},
              "-",
              {:date_year, year}
            ],
            time: time,
            zone: zone
          ]}
       ]) do
    {:internal_date, {date, month, year, time, zone}}
  end

  defp extract_msg_att("ENVELOPE", [{:envelope, envelope}]) do
    {:envelope, envelope}
  end

  # an item that Blop does not know must not cost the caller the rest of the reply
  defp extract_msg_att(name, rest), do: {:unknown, [name | rest]}

  defp bytes({:literal, [_size, bytes]}), do: bytes
  # the server has no such content
  defp bytes("NIL"), do: ""
  defp bytes(quoted), do: quoted

  defp section_name(section) do
    section |> section_text() |> String.trim_leading("[") |> String.trim_trailing("]")
  end

  defp section_text(text) when is_binary(text), do: text
  defp section_text({_name, value}) when is_integer(value), do: Integer.to_string(value)
  defp section_text({_name, children}), do: section_text(children)
  defp section_text(list) when is_list(list), do: Enum.map_join(list, &section_text/1)

  defp extract_mbx_flags(flags) do
    Enum.map(flags, &extract_mbx_flag/1)
  end

  defp extract_mbx_flag({:mbx_list_sflag, ["\\" <> flag]}) do
    flag
  end

  defp extract_mbx_flag({:mbx_list_oflag, [flag_extension: ["\\", {:atom, flag}]]}) do
    flag
  end

  # Mail raises on header bytes that are not UTF-8 (an unencoded GBK Subject, say), and on headers
  # it cannot read, such as a Date that is not a date. One bad message must not lose the others, so
  # each step gives up a little more of the message. Bodies are left as they came so callers can
  # convert them from their charset.
  defp parse_message(raw) do
    with :error <- try_parse(latin1_headers(raw)),
         readable = raw |> latin1_headers() |> readable_headers(),
         :error <- try_parse(readable),
         # the headers of a part inside a multipart message may not be UTF-8 either
         :error <- try_parse(latin1_to_utf8(readable)) do
      # or not be readable at all, then the body is returned in one piece
      {headers, body} = split_message(readable)
      %{Mail.Parsers.RFC2822.parse(headers <> "\r\n\r\n") | body: body, multipart: false}
    end
  end

  defp try_parse(raw) do
    Mail.Parsers.RFC2822.parse(raw)
  rescue
    _ -> :error
  end

  # The message without the headers that Mail cannot read.
  defp readable_headers(raw) do
    {headers, body} = split_message(raw)

    headers =
      headers
      # a line that starts with a space or a tab continues the one before it
      |> String.split(~r/\r\n(?![ \t])/)
      |> Enum.reject(&(try_parse(&1 <> "\r\n\r\n") == :error))
      |> Enum.join("\r\n")

    headers <> "\r\n\r\n" <> body
  end

  defp split_message(raw) do
    case :binary.split(raw, "\r\n\r\n") do
      [headers, body] -> {headers, body}
      [headers] -> {headers, ""}
    end
  end

  defp latin1_headers(raw) do
    case :binary.split(raw, "\r\n\r\n") do
      [headers, rest] ->
        if String.valid?(headers) do
          raw
        else
          latin1_to_utf8(headers) <> "\r\n\r\n" <> rest
        end

      [_] ->
        raw
    end
  end

  defp latin1_to_utf8(binary), do: :unicode.characters_to_binary(binary, :latin1, :utf8)
end
