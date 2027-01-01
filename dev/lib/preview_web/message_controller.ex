defmodule PreviewWeb.MessageController do
  @moduledoc """
  Message content for the reading pane. It comes from strangers, so it is always sandboxed.

  Text is sent in the charset the message declares and the browser does the conversion.
  """
  use Phoenix.Controller, formats: []
  import Plug.Conn

  @csp "sandbox; default-src 'none'; img-src 'self' data: https:; style-src 'unsafe-inline'"

  def body(conn, %{"section" => section} = params) do
    with {:ok, folder, sequence} <- message(params),
         {:ok, part, bytes} <- Preview.Mail.part(folder, sequence, section) do
      if part.subtype == "html" do
        content(conn, "text/html", charset(part, bytes), link_images(bytes, folder, sequence))
      else
        content(conn, "text/plain", charset(part, bytes), bytes)
      end
    else
      error -> failed(conn, error)
    end
  end

  def part(conn, %{"section" => section} = params) do
    with {:ok, folder, sequence} <- message(params),
         {:ok, part, bytes} <- Preview.Mail.part(folder, sequence, section) do
      if params["inline"] && part.type == "image" do
        conn
        |> sandbox()
        |> put_resp_content_type("image/#{String.replace(part.subtype, ~r/[^\w.+-]/, "")}", nil)
        |> send_resp(200, bytes)
      else
        name = Preview.Mail.filename(part) || "part-#{section}"
        conn |> sandbox() |> send_download({:binary, bytes}, filename: name)
      end
    else
      error -> failed(conn, error)
    end
  end

  def source(conn, params) do
    with {:ok, folder, sequence} <- message(params),
         {:ok, bytes} <- Preview.Mail.source(folder, sequence) do
      content(conn, "text/plain", "utf-8", bytes)
    else
      error -> failed(conn, error)
    end
  end

  # images the html refers to as cid:... are found by their Content-ID
  defp link_images(html, folder, sequence) do
    with true <- html =~ "cid:",
         {:ok, %{parts: parts}} <- Preview.Mail.open(folder, sequence) do
      for %{type: "image", id: id, section: section} when is_binary(id) <- parts, reduce: html do
        html ->
          query =
            URI.encode_query(folder: folder, sequence: sequence, section: section, inline: 1)

          cid = id |> String.trim() |> String.trim_leading("<") |> String.trim_trailing(">")
          :binary.replace(html, "cid:" <> cid, "/part?" <> query, [:global])
      end
    else
      _ -> html
    end
  end

  defp charset(part, bytes) do
    declared = String.replace(part.params["charset"] || "utf-8", ~r/[^\w.:-]/, "")

    # a part without a charset is reported as us-ascii, whatever it holds
    if String.downcase(declared) == "us-ascii" and String.valid?(bytes),
      do: "utf-8",
      else: declared
  end

  defp message(%{"folder" => folder, "sequence" => sequence}) do
    case Integer.parse(sequence) do
      {sequence, ""} when sequence > 0 -> {:ok, folder, sequence}
      _ -> {:error, :bad_sequence}
    end
  end

  defp message(_), do: {:error, :bad_request}

  defp content(conn, type, charset, body) do
    conn |> sandbox() |> put_resp_content_type(type, charset) |> send_resp(200, body)
  end

  defp failed(conn, {:error, reason}) do
    reason = if is_binary(reason), do: reason, else: inspect(reason)
    conn |> sandbox() |> put_resp_content_type("text/plain") |> send_resp(502, reason)
  end

  defp sandbox(conn) do
    conn
    |> put_resp_header("content-security-policy", @csp)
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("cache-control", "no-store")
  end
end
