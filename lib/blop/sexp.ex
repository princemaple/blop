defmodule Blop.SExp do
  @moduledoc false

  # Reads the s-expressions IMAP uses: parenthesised lists, quoted strings, `{n}` literals, NIL,
  # numbers and atoms. NIL becomes nil, numbers integers, strings and atoms binaries.

  @spec read(binary) :: {:ok, term, binary} | {:error, term}
  def read(<<"(", rest::binary>>), do: read_list(skip_space(rest), [])

  def read(<<"\"", rest::binary>>), do: read_quoted(rest, [])

  def read(<<"{", rest::binary>>) do
    with [size, after_size] <- :binary.split(rest, "}"),
         {n, ""} <- Integer.parse(size),
         <<"\r\n", data::binary-size(^n), tail::binary>> <- after_size do
      {:ok, data, tail}
    else
      _ -> {:error, :bad_literal}
    end
  end

  def read(""), do: {:error, :unexpected_end}

  def read(binary) do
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

  def skip_space(<<char, rest::binary>>) when char in [?\s, ?\t, ?\r, ?\n], do: skip_space(rest)
  def skip_space(binary), do: binary
end
