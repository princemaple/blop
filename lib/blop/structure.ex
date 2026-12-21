defmodule Blop.Structure do
  @moduledoc ~S"""
  The MIME tree of a message, as returned by the IMAP `BODYSTRUCTURE` fetch item.

  `parse/1` turns the s-expression into a tree of maps. A leaf part looks like

      %{
        section: "1.2",
        type: "text",
        subtype: "html",
        params: %{"charset" => "gb2312"},
        id: nil,
        description: nil,
        encoding: "base64",
        size: 8,
        disposition: {"attachment", %{"filename" => "a.pdf"}}
      }

  and a multipart node has the keys `:section`, `:type` (`"multipart"`), `:subtype`, `:params`
  and `:parts`. The `:section` of the top-level multipart is `nil`, its children are `"1"`, `"2"`
  and so on, and the children of a nested multipart are `"1.1"`, `"1.2"`. A message that is not
  multipart is the single section `"1"`. `message/rfc822` parts are leaves, their inner message is
  not descended into.

  Types, subtypes, encodings and parameter names are lowercased, parameter values are kept as the
  server sent them. Parameters are not RFC 2231 decoded, so a `filename*` key stays as it is.
  """

  @type params :: %{optional(String.t()) => String.t()}

  @type leaf :: %{
          section: String.t(),
          type: String.t(),
          subtype: String.t(),
          params: params,
          id: String.t() | nil,
          description: String.t() | nil,
          encoding: String.t() | nil,
          size: non_neg_integer() | nil,
          disposition: {String.t(), params} | nil
        }

  @type multipart :: %{
          section: String.t() | nil,
          type: String.t(),
          subtype: String.t(),
          params: params,
          parts: [t]
        }

  @type t :: leaf | multipart

  @doc """
  Parse a `BODYSTRUCTURE` s-expression, for example the list after `BODYSTRUCTURE ` in a FETCH reply.

  Anything after the closing parenthesis is ignored.
  """
  @spec parse(binary) :: {:ok, t} | {:error, term}
  def parse(binary) when is_binary(binary) do
    case read(skip_space(binary)) do
      {:ok, list, _rest} when is_list(list) -> build(list, nil, true)
      {:ok, _, _} -> {:error, :not_a_list}
      {:error, _} = error -> error
    end
  end

  @doc """
  Return the leaf parts of a structure in order.
  """
  @spec flatten(t) :: [leaf]
  def flatten(%{parts: parts}), do: Enum.flat_map(parts, &flatten/1)
  def flatten(leaf), do: [leaf]

  @doc """
  Decode the bytes of a part using its `:encoding`.

  `base64` and `quoted-printable` are decoded, `7bit`, `8bit`, `binary` and unknown encodings are
  returned unchanged. The result is not converted from the part's charset.
  """
  @spec decode(binary, String.t() | nil) :: binary
  def decode(bytes, nil), do: bytes
  def decode(bytes, encoding), do: Mail.Encoder.decode(bytes, encoding)

  defp read(<<"(", rest::binary>>), do: read_list(skip_space(rest), [])

  defp read(<<"\"", rest::binary>>), do: read_quoted(rest, [])

  defp read(<<"{", rest::binary>>) do
    with [size, after_size] <- :binary.split(rest, "}"),
         {n, ""} <- Integer.parse(size),
         <<"\r\n", data::binary-size(^n), tail::binary>> <- after_size do
      {:ok, data, tail}
    else
      _ -> {:error, :bad_literal}
    end
  end

  defp read(""), do: {:error, :unexpected_end}

  defp read(binary) do
    case Regex.run(~r/\A[^\s()"{]+/, binary) do
      [atom] ->
        rest = binary_part(binary, byte_size(atom), byte_size(binary) - byte_size(atom))
        {:ok, atom(atom), rest}

      nil ->
        {:error, {:unexpected, binary_part(binary, 0, min(byte_size(binary), 20))}}
    end
  end

  defp atom(atom) do
    cond do
      String.upcase(atom) == "NIL" -> nil
      Regex.match?(~r/\A\d+\z/, atom) -> String.to_integer(atom)
      true -> atom
    end
  end

  defp read_list(<<")", rest::binary>>, acc), do: {:ok, Enum.reverse(acc), rest}
  defp read_list("", _acc), do: {:error, :unexpected_end}

  defp read_list(binary, acc) do
    with {:ok, value, rest} <- read(binary) do
      read_list(skip_space(rest), [value | acc])
    end
  end

  defp read_quoted(<<"\\", char, rest::binary>>, acc), do: read_quoted(rest, [char | acc])

  defp read_quoted(<<"\"", rest::binary>>, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp read_quoted(<<char, rest::binary>>, acc), do: read_quoted(rest, [char | acc])
  defp read_quoted("", _acc), do: {:error, :unexpected_end}

  defp skip_space(<<char, rest::binary>>) when char in [?\s, ?\t, ?\r, ?\n], do: skip_space(rest)
  defp skip_space(binary), do: binary

  defp build([first | _] = list, section, _top?) when is_list(first) do
    {parts, [subtype | extension]} = Enum.split_while(list, &is_list/1)

    children =
      parts
      |> Enum.with_index(1)
      |> Enum.map(fn {part, index} -> build(part, child_section(section, index), false) end)

    case Enum.find(children, &match?({:error, _}, &1)) do
      nil ->
        {:ok,
         %{
           section: section,
           type: "multipart",
           subtype: downcase(subtype),
           params: params(Enum.at(extension, 0)),
           parts: Enum.map(children, fn {:ok, child} -> child end)
         }}

      error ->
        error
    end
  end

  defp build([type, subtype, params, id, description, encoding, size | rest], section, top?) do
    type = downcase(type)
    subtype = downcase(subtype)

    disposition_at =
      case {type, subtype} do
        {"text", _} -> 2
        {"message", "rfc822"} -> 4
        _ -> 1
      end

    {:ok,
     %{
       section: if(top?, do: "1", else: section),
       type: type,
       subtype: subtype,
       params: params(params),
       id: id,
       description: description,
       encoding: downcase(encoding),
       size: size,
       disposition: disposition(Enum.at(rest, disposition_at))
     }}
  end

  defp build(_, _, _), do: {:error, :bad_structure}

  defp child_section(nil, index), do: Integer.to_string(index)
  defp child_section(section, index), do: "#{section}.#{index}"

  defp params(list) when is_list(list) do
    list
    |> Enum.chunk_every(2, 2, :discard)
    |> Map.new(fn [key, value] -> {downcase(key), value} end)
  end

  defp params(_), do: %{}

  defp disposition([type, params | _]) when is_binary(type), do: {downcase(type), params(params)}
  defp disposition(_), do: nil

  defp downcase(value) when is_binary(value), do: String.downcase(value)
  defp downcase(value), do: value
end
