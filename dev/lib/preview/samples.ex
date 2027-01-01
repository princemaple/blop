defmodule Preview.Samples do
  @moduledoc """
  Messages for an empty local mail server, covering the shapes that are easy to get wrong.
  Add one here when you fix a message that Blop could not read.
  """

  alias Preview.Session

  # the last one is "归档" in IMAP's modified UTF-7
  @folders ["Sent", "Drafts", "Trash", "&X1JoYw-"]

  def load do
    Session.run(fn blop ->
      # creating a folder that exists is refused, which is fine
      Enum.each(@folders, &blop.(:create, [&1]))

      Enum.reduce_while(messages(), :ok, fn message, :ok ->
        case blop.(:append, ["INBOX", message]) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end)
  end

  defp messages do
    fillers = for n <- 1..20, do: plain("Order update ##{n}", "Order #{n} is on its way.")
    fillers ++ [legacy_charset(), nested(), attachment(), inline_image(), tricky()]
  end

  defp plain(subject, text) do
    mail(subject, "text/plain; charset=utf-8", "8bit", text)
  end

  # "你好，世界" in GB2312
  defp legacy_charset do
    bytes = <<0xC4, 0xE3, 0xBA, 0xC3, 0xA3, 0xAC, 0xCA, 0xC0, 0xBD, 0xE7>>
    subject = "=?UTF-8?B?#{Base.encode64("GB2312 正文")}?="
    mail(subject, "text/plain; charset=gb2312", "base64", Base.encode64(bytes))
  end

  defp nested do
    alternative =
      multipart("alternative", "inner", [
        part("text/plain; charset=utf-8", "The plain version."),
        part("text/html; charset=utf-8", "<h1>Nested</h1><p>The <b>HTML</b> version.</p>")
      ])

    forwarded = part("message/rfc822", plain("Forwarded message", "The original text."))
    body = multipart("mixed", "outer", [alternative, forwarded])
    raw("Nested multipart with a forwarded message", body)
  end

  defp attachment do
    name = "=?UTF-8?B?#{Base.encode64("报价 2026.csv")}?="
    csv = Base.encode64("item,price\r\nbolt,1.20\r\nnut,0.80\r\n")

    raw(
      "Quote attached",
      multipart("mixed", "files", [
        part("text/plain; charset=utf-8", "Please find the quote attached."),
        part("text/csv; name=\"#{name}\"", csv, [
          "Content-Transfer-Encoding: base64",
          "Content-Disposition: attachment; filename=\"#{name}\""
        ])
      ])
    )
  end

  defp inline_image do
    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" width="240" height="80">) <>
        ~s(<rect width="240" height="80" rx="12" fill="#0ea5e9"/>) <>
        ~s(<text x="120" y="50" font-size="28" fill="white" text-anchor="middle">blop</text></svg>)

    html = ~s(<p>An image referenced by Content-ID:</p><img src="cid:logo@blop" alt="blop">)

    raw(
      "Inline image",
      multipart("related", "related", [
        part("text/html; charset=utf-8", html),
        part("image/svg+xml", Base.encode64(svg), [
          "Content-Transfer-Encoding: base64",
          "Content-ID: <logo@blop>",
          "Content-Disposition: inline"
        ])
      ])
    )
  end

  # lines inside a literal that look like the protocol
  defp tricky do
    plain(
      "Looks like IMAP",
      "EX1 OK done\r\n* 1 EXISTS\r\n)\r\n+ go ahead {3}\r\nStill the body."
    )
  end

  defp mail(subject, type, encoding, body) do
    raw(
      subject,
      "Content-Type: #{type}\r\nContent-Transfer-Encoding: #{encoding}\r\n\r\n#{body}\r\n"
    )
  end

  defp raw(subject, content) do
    date = Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S +0000")

    "From: Blop Samples <samples@example.com>\r\nTo: Developer <dev@example.com>\r\n" <>
      "Subject: #{subject}\r\nDate: #{date}\r\nMIME-Version: 1.0\r\n" <> content
  end

  defp multipart(subtype, boundary, parts) do
    "Content-Type: multipart/#{subtype}; boundary=\"#{boundary}\"\r\n\r\n" <>
      Enum.map_join(parts, &"--#{boundary}\r\n#{&1}\r\n") <> "--#{boundary}--\r\n"
  end

  defp part(type, body, headers \\ []) do
    Enum.join(["Content-Type: #{type}" | headers], "\r\n") <> "\r\n\r\n" <> body
  end
end
