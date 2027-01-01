defmodule Preview.Mail do
  @moduledoc """
  What the mailbox page needs from Blop: a page of headers, a message's parts, and their bytes.
  """

  alias Blop.{Mailbox, Request, Structure}
  alias Preview.Session

  @page_size 20

  @doc "A page of messages, newest first. `top` is the highest sequence number on it, or nil."
  def list(folder, top) do
    Session.run(fn blop ->
      with {:ok, total} <- select(blop, folder) do
        top = min(top || total, total)
        bottom = max(top - @page_size + 1, 1)

        with {:ok, messages} <- headers(blop, bottom, top) do
          {:ok,
           %{
             messages: messages,
             total: total,
             top: top,
             newer: if(top < total, do: min(top + @page_size, total)),
             older: if(bottom > 1, do: bottom - 1)
           }}
        end
      end
    end)
  end

  defp headers(_blop, _bottom, 0), do: {:ok, []}

  defp headers(blop, bottom, top) do
    request = Request.fetch(Request.sequence_set(bottom..top//1), "(FLAGS BODY.PEEK[HEADER])")

    with {:ok, replies} <- blop.(:exec, [request]) do
      messages =
        for reply when is_list(reply) <- replies,
            %Mail.Message{} = mail <- reply,
            do: {mail, Keyword.get(Enum.filter(reply, &match?({:flags, _}, &1)), :flags, [])}

      {:ok,
       messages
       |> Enum.zip_with(bottom..top//1, &summary/2)
       |> Enum.reverse()}
    end
  end

  defp summary({mail, flags}, sequence) do
    headers = mail.headers

    %{
      sequence: sequence,
      subject: presence(text(headers["subject"])) || "(no subject)",
      from: address(headers["from"]),
      to: headers["to"] |> List.wrap() |> Enum.map_join(", ", &address/1),
      sender: sender(headers["from"]),
      date: headers["date"],
      seen?: flag?(flags, "seen"),
      attachments?: match?(["multipart/mixed" | _], List.wrap(headers["content-type"]))
    }
  end

  defp flag?(flags, name) do
    flags |> inspect() |> String.downcase() |> String.contains?(name)
  end

  @doc "The structure of a message, with the part to show and the attachments picked out."
  def open(folder, sequence) do
    Session.run(fn blop ->
      with {:ok, _} <- select(blop, folder),
           {:ok, structure} <- blop.(:fetch_structure, [sequence]) do
        parts = Structure.flatten(structure)
        {attachments, others} = Enum.split_with(parts, &attachment?/1)

        {:ok,
         %{
           parts: parts,
           attachments: attachments,
           body:
             Enum.find(others, &match?(%{type: "text", subtype: "html"}, &1)) ||
               Enum.find(others, &match?(%{type: "text"}, &1))
         }}
      end
    end)
  end

  @doc "One part, decoded from its transfer encoding but still in its charset."
  def part(folder, sequence, section) do
    with {:ok, %{parts: parts}} <- open(folder, sequence),
         %{} = part <- Enum.find(parts, {:error, :not_found}, &(&1.section == section)),
         {:ok, bytes} <- section(folder, sequence, section) do
      {:ok, part, Structure.decode(bytes, part.encoding)}
    end
  end

  @doc "The message as it is stored."
  def source(folder, sequence) do
    with {:ok, header} <- section(folder, sequence, "HEADER"),
         {:ok, text} <- section(folder, sequence, "TEXT") do
      # GreenMail leaves out the blank line that ends the header
      blank = if String.ends_with?(header, "\r\n\r\n"), do: "", else: "\r\n"
      {:ok, header <> blank <> text}
    end
  end

  defp section(folder, sequence, section) do
    Session.run(fn blop ->
      with {:ok, _} <- select(blop, folder) do
        blop.(:fetch_section, [sequence, section])
      end
    end)
  end

  def mark_seen(folder, sequence, seen?) do
    Session.run(fn blop ->
      with {:ok, _} <- select(blop, folder) do
        item = if seen?, do: "+FLAGS", else: "-FLAGS"
        blop.(:exec, [Request.store(sequence, item, "(\\Seen)")])
      end
    end)
  end

  def append(folder, to, subject, text) do
    message =
      Mail.build()
      |> Mail.put_to(to)
      |> Mail.put_from("blop@example.com")
      |> Mail.put_subject(subject)
      |> Mail.Message.put_header("date", DateTime.utc_now())
      |> Mail.put_text(text)

    Session.run(fn blop -> blop.(:append, [folder, message]) end)
  end

  defp select(blop, folder) do
    case blop.(:select, [folder]) do
      %{exists: total} -> {:ok, total || 0}
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp attachment?(%{disposition: {"attachment", _}}), do: true
  defp attachment?(%{disposition: {"inline", _}}), do: false
  defp attachment?(part), do: filename(part) != nil

  def filename(part) do
    params =
      case part.disposition do
        {_kind, params} -> params
        nil -> %{}
      end

    name =
      extended(params["filename*"]) || params["filename"] ||
        extended(part.params["name*"]) || part.params["name"]

    name && decode_words(name)
  end

  # RFC 2231: utf-8''%E6%8A%A5.pdf
  defp extended(nil), do: nil
  defp extended(value), do: value |> String.split("'") |> List.last() |> URI.decode() |> text()

  # =?UTF-8?B?...?= is decoded by Mail's header parser
  defp decode_words(name) do
    text(Mail.Parsers.RFC2822.parse("X: #{name}\r\n\r\n").headers["x"]) || name
  rescue
    _ -> name
  end

  def folder_label(folder), do: Mailbox.decode_name(folder)

  def selectable?(folder) do
    "noselect" not in Enum.map(folder.flags, &String.downcase/1)
  end

  @doc "What a folder is for, from its special-use flag or, failing that, its name."
  def folder_kind(folder) do
    hints = [folder_label(folder) | folder.flags] |> Enum.join(" ") |> String.downcase()

    Enum.find_value(
      [
        inbox: "inbox",
        sent: "sent",
        drafts: "draft",
        trash: "trash",
        trash: "deleted",
        junk: "junk",
        junk: "spam",
        archive: "archive"
      ],
      :folder,
      fn {kind, hint} -> if String.contains?(hints, hint), do: kind end
    )
  end

  defp sender({name, email}), do: presence(text(name)) || text(email)
  defp sender(other), do: presence(address(other)) || "(unknown sender)"

  defp address({name, email}) do
    if presence(text(name)), do: "#{text(name)} <#{text(email)}>", else: text(email)
  end

  defp address([first | _]), do: address(first)
  defp address(other), do: text(other) || ""

  # Mail drops the charset of encoded words, so a legacy one arrives as raw bytes
  defp text(nil), do: nil
  defp text([value | _]), do: text(value)

  defp text(value) when is_binary(value) do
    if String.valid?(value), do: value, else: String.replace_invalid(value)
  end

  defp text(other), do: inspect(other)

  defp presence(value), do: if(value && String.trim(value) != "", do: value)
end
