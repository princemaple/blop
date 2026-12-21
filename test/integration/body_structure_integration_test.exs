defmodule Blop.BodyStructureIntegrationTest do
  use ExUnit.Case

  alias Blop.{Client, Request, Structure}

  @moduletag :integration

  @conn_opts [socket_module: :gen_tcp, gen_tcp: [:binary, active: false]]

  # "测试" in GB2312
  @gbk_text <<0xB2, 0xE2, 0xCA, 0xD4>>
  @pdf "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n"

  defp uniq(prefix),
    do: "#{prefix}#{System.os_time(:millisecond)}x#{System.unique_integer([:positive])}"

  defp wrap(base64), do: base64 |> String.graphemes() |> Enum.chunk_every(76) |> Enum.join("\r\n")

  defp message(pdf) do
    filename = "=?UTF-8?B?" <> Base.encode64("报告.pdf") <> "?="

    Enum.join(
      [
        "From: a@example.com",
        "To: b@example.com",
        "Subject: structure",
        "MIME-Version: 1.0",
        ~s(Content-Type: multipart/mixed; boundary="outer"),
        "",
        "--outer",
        ~s(Content-Type: multipart/alternative; boundary="inner"),
        "",
        "--inner",
        "Content-Type: text/plain; charset=us-ascii",
        "Content-Transfer-Encoding: 7bit",
        "",
        "hello",
        "--inner",
        "Content-Type: text/html; charset=gb2312",
        "Content-Transfer-Encoding: base64",
        "",
        Base.encode64("<p>" <> @gbk_text <> "</p>"),
        "--inner--",
        "--outer",
        ~s(Content-Type: application/pdf; name="#{filename}"),
        "Content-Transfer-Encoding: base64",
        ~s(Content-Disposition: attachment; filename="#{filename}"),
        "",
        wrap(Base.encode64(pdf)),
        "--outer--",
        ""
      ],
      "\r\n"
    )
  end

  defp setup_client(pdf \\ @pdf) do
    {:ok, client} = Client.new([host: "localhost", port: 3143, timeout: 20_000] ++ @conn_opts)
    :ok = Client.login(client, "user#{System.unique_integer([:positive])}", "pass")
    folder = uniq("Structure")
    :ok = Client.create(client, folder)
    Client.list(client)
    {:ok, _} = Client.append(client, folder, message(pdf))
    Client.select(client, folder)
    client
  end

  test "fetch_structure returns the MIME tree with section numbers" do
    client = setup_client()

    assert {:ok, tree} = Client.fetch_structure(client, 1)
    assert %{type: "multipart", subtype: "mixed", section: nil, parts: [alt, pdf]} = tree
    assert %{subtype: "alternative", section: "1", parts: [plain, html]} = alt

    assert %{section: "1.1", type: "text", subtype: "plain", encoding: "7bit"} = plain
    assert %{section: "1.2", subtype: "html", encoding: "base64"} = html
    assert String.downcase(html.params["charset"]) == "gb2312"

    assert %{section: "2", type: "application", subtype: "pdf", encoding: "base64"} = pdf
    assert {"attachment", %{"filename" => filename}} = pdf.disposition
    assert filename == "=?UTF-8?B?" <> Base.encode64("报告.pdf") <> "?="

    assert Enum.map(Structure.flatten(tree), & &1.section) == ["1.1", "1.2", "2"]
  end

  test "fetch_section returns the raw bytes of each part" do
    client = setup_client()
    {:ok, tree} = Client.fetch_structure(client, 1)
    [plain, html, pdf] = Structure.flatten(tree)

    assert {:ok, raw} = Client.fetch_section(client, 1, plain.section)
    assert Structure.decode(raw, plain.encoding) |> String.trim() == "hello"

    assert {:ok, raw} = Client.fetch_section(client, 1, html.section)
    assert Structure.decode(raw, html.encoding) == "<p>" <> @gbk_text <> "</p>"

    assert {:ok, raw} = Client.fetch_section(client, 1, pdf.section)
    assert Structure.decode(raw, pdf.encoding) == @pdf

    assert {:ok, mime} = Client.fetch_section(client, 1, "2.MIME")
    assert mime =~ "Content-Transfer-Encoding: base64"
  end

  test "BODY.PEEK leaves the message unseen" do
    client = setup_client()

    assert {:ok, _} = Client.fetch_structure(client, 1)
    assert {:ok, _} = Client.fetch_section(client, 1, "2")
    assert {:ok, _} = Client.fetch_section(client, 1, "1.1")

    seen? = fn ->
      {:ok, [[flags: flags] | _]} = Client.exec(client, Request.fetch("1", "FLAGS"))
      Enum.any?(flags, &match?({:flag_fetch, [flag: "\\Seen"]}, &1))
    end

    refute seen?.()

    # control: a fetch without PEEK does mark it, so the check above can fail
    assert {:ok, _} = Client.exec(client, Request.fetch("1", "BODY[1.1]"))
    assert seen?.()
  end

  test "an attachment of 1 MB round-trips" do
    pdf = :crypto.strong_rand_bytes(1_048_576)
    client = setup_client(pdf)

    assert {:ok, tree} = Client.fetch_structure(client, 1)
    attachment = List.last(Structure.flatten(tree))
    assert attachment.section == "2"

    assert {:ok, raw} = Client.fetch_section(client, 1, "2")
    assert Structure.decode(raw, attachment.encoding) == pdf
  end

  test "a missing message or part" do
    client = setup_client()

    assert {:error, :not_found} = Client.fetch_structure(client, 7)
    assert {:error, _} = Client.fetch_section(client, 1, "9")
    assert {:error, :invalid_section} = Client.fetch_section(client, 1, "1 BODY[")
    assert {:ok, _} = Client.fetch_structure(client, 1)
  end

  test "Client.fetch skips part bodies and keeps returning messages" do
    client = setup_client()

    assert [] = Client.fetch(client, "1", "BODY.PEEK[TEXT]")
    assert [] = Client.fetch(client, "1", "BODY.PEEK[2]")
    assert [%Mail.Message{}] = Client.fetch(client, "1", "BODY.PEEK[2.MIME]")
    assert [%Mail.Message{}] = Client.fetch(client, "1")
  end
end
