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

  defp extract_msg_att(["RFC822", ".HEADER", {:literal, [_number, body]}]) do
    parse_message(body)
  end

  defp extract_msg_att(["RFC822", {:literal, [_number, body]}]) do
    parse_message(body)
  end

  defp extract_msg_att(["BODY", section, {:literal, [_number, body]}]) do
    name = section_name(section)

    if Regex.match?(~r/\A(\d+(\.\d+)*(\.TEXT)?|TEXT)\z/i, name) do
      {:body_section, name, body}
    else
      parse_message(body)
    end
  end

  # `Blop.Client.fetch_structure/2` has a better form of it
  defp extract_msg_att(["BODY", {:body, body}]), do: {:body_structure, body}
  defp extract_msg_att(["BODY", "STRUCTURE", {:body, body}]), do: {:body_structure, body}

  defp extract_msg_att(["FLAGS" | flags]) do
    {:flags, Enum.reject(flags, &(&1 in ~w|( )|))}
  end

  defp extract_msg_att(["UID", {:uniqueid, [nz_number: number]}]) do
    {:uid, number}
  end

  defp extract_msg_att(["RFC822.SIZE", {:number, number}]) do
    {:size, number}
  end

  defp extract_msg_att([
         "INTERNALDATE",
         date_time: [
           date_text: [
             {:date_day, date},
             "-",
             {:date_month, month},
             "-",
             {:date_year, year}
           ],
           time: time,
           zone: zone
         ]
       ]) do
    {:internal_date, {date, month, year, time, zone}}
  end

  defp extract_msg_att(["ENVELOPE", {:envelope, envelope}]) do
    {:envelope, envelope}
  end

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

  # Mail raises on header bytes that are not UTF-8 (an unencoded GBK Subject, say).
  # Bodies are left as they came so callers can convert them from their charset.
  defp parse_message(raw) do
    raw
    |> latin1_headers()
    |> Mail.Parsers.RFC2822.parse()
  rescue
    FunctionClauseError ->
      # a part header inside a multipart message is the only place left
      raw
      |> latin1_to_utf8()
      |> Mail.Parsers.RFC2822.parse()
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
