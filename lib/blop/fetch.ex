defmodule Blop.Fetch do
  @moduledoc false

  # Reads the attributes of untagged FETCH responses from a raw reply. The reply is walked line
  # by line and each `* n FETCH (...)` list is read as an s-expression, so attributes may come in
  # any order, values may be quoted strings or literals, and bytes inside a literal are never
  # mistaken for protocol lines.

  @type response :: %{sequence: pos_integer(), attributes: [{String.t(), term}]}

  @spec responses(binary) :: {:ok, [response]} | {:error, term}
  def responses(raw), do: scan(raw, [])

  @doc """
  The first value of the attribute `name` (compared case-insensitively), or `:error`.
  """
  @spec attribute([response], String.t()) :: {:ok, term} | :error
  def attribute(responses, name) do
    name = String.upcase(name)

    Enum.find_value(responses, :error, fn %{attributes: attributes} ->
      Enum.find_value(attributes, fn {key, value} ->
        if String.upcase(key) == name, do: {:ok, value}
      end)
    end)
  end

  defp scan("", acc), do: {:ok, Enum.reverse(acc)}

  defp scan(raw, acc) do
    case Regex.run(~r/\A\* (\d+) FETCH \(/i, raw) do
      [prefix, sequence] ->
        list_start = byte_size(prefix) - 1
        list = binary_part(raw, list_start, byte_size(raw) - list_start)

        with {:ok, items, rest} when is_list(items) <- Blop.SExp.read(list) do
          scan(next_line(rest), [response(sequence, items) | acc])
        else
          {:error, _} = error -> error
          _ -> {:error, :bad_fetch}
        end

      nil ->
        scan(next_line(raw), acc)
    end
  end

  defp response(sequence, items) do
    attributes =
      items
      |> Enum.chunk_every(2, 2, :discard)
      |> Enum.filter(fn [key, _value] -> is_binary(key) end)
      |> Enum.map(fn [key, value] -> {key, value} end)

    %{sequence: String.to_integer(sequence), attributes: attributes}
  end

  defp next_line(binary) do
    case :binary.split(binary, "\n") do
      [_line, rest] -> rest
      [_line] -> ""
    end
  end
end
