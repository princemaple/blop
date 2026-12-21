defmodule Blop.StructureTest do
  use ExUnit.Case, async: true

  alias Blop.Structure

  @mixed ~S|(((“text” “plain” (“charset” “utf-8”) NIL NIL “7BIT” 5 1 NIL NIL NIL)| <>
           ~S|(“text” “html” (“charset” “gb2312”) NIL NIL “base64” 8 1 NIL NIL NIL) “alternative” (“boundary” “a1”) NIL NIL)| <>
           ~S|(“application” “pdf” (“name” “a.pdf”) NIL NIL “base64” 8 NIL (“attachment” (“filename” “a.pdf”)) NIL) “mixed” (“boundary” “m1”) NIL NIL)|

  defp mixed, do: String.replace(@mixed, ["“", "”"], "\"")

  test "numbers the sections of an alternative inside a mixed message" do
    assert {:ok,
            %{type: "multipart", subtype: "mixed", section: nil, params: %{"boundary" => "m1"}} =
              tree} =
             Structure.parse(mixed())

    assert [%{type: "multipart", subtype: "alternative", section: "1", parts: [plain, html]}, pdf] =
             tree.parts

    assert %{section: "1.1", type: "text", subtype: "plain", encoding: "7bit", size: 5} = plain
    assert plain.params == %{"charset" => "utf-8"}
    assert plain.id == nil and plain.disposition == nil

    assert %{
             section: "1.2",
             subtype: "html",
             encoding: "base64",
             params: %{"charset" => "gb2312"}
           } =
             html

    assert %{
             section: "2",
             type: "application",
             subtype: "pdf",
             size: 8,
             disposition: {"attachment", %{"filename" => "a.pdf"}}
           } = pdf
  end

  test "flatten returns the leaves in order" do
    {:ok, tree} = Structure.parse(mixed())
    assert tree |> Structure.flatten() |> Enum.map(& &1.section) == ["1.1", "1.2", "2"]
  end

  test "a single part message is section 1" do
    raw = ~S|("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 12 1 NIL NIL NIL)|

    assert {:ok,
            %{section: "1", type: "text", subtype: "plain", params: %{"charset" => "US-ASCII"}}} =
             Structure.parse(raw)

    assert {:ok, [%{section: "1"}]} =
             with({:ok, t} <- Structure.parse(raw), do: {:ok, Structure.flatten(t)})
  end

  test "NIL fields become nil or an empty map" do
    raw = ~S|("application" "octet-stream" NIL NIL NIL "binary" NIL)|

    assert {:ok,
            %{
              params: %{},
              id: nil,
              description: nil,
              encoding: "binary",
              size: nil,
              disposition: nil
            }} =
             Structure.parse(raw)
  end

  test "a multipart without extension data" do
    raw =
      ~S|(("text" "plain" NIL NIL NIL "7bit" 1 1)("text" "html" NIL NIL NIL "7bit" 2 1) "alternative")|

    assert {:ok, %{params: %{}, parts: [%{section: "1"}, %{section: "2"}]}} = Structure.parse(raw)
  end

  test "escaped quotes and backslashes in strings" do
    raw =
      ~S|("application" "pdf" ("name" "say \"hi\" \\ x.pdf") "<id@x>" "a \"b\"" "base64" 3 NIL ("inline" ("filename" "q\".pdf")) NIL)|

    assert {:ok, leaf} = Structure.parse(raw)
    assert leaf.params == %{"name" => ~S|say "hi" \ x.pdf|}
    assert leaf.id == "<id@x>"
    assert leaf.description == ~S|a "b"|
    assert leaf.disposition == {"inline", %{"filename" => ~S|q".pdf|}}
  end

  test "a literal inside the structure" do
    raw =
      "(\"application\" \"pdf\" (\"name\" {10}\r\nwe)ird\" \"x) NIL NIL \"base64\" 3 NIL " <>
        "(\"attachment\" (\"filename\" {5}\r\na b c)) NIL)"

    assert {:ok, leaf} = Structure.parse(raw)
    assert leaf.params == %{"name" => ~s|we)ird" "x|}
    assert leaf.disposition == {"attachment", %{"filename" => "a b c"}}
    assert leaf.size == 3
  end

  test "message/rfc822 is a leaf" do
    raw =
      ~S|(("text" "plain" NIL NIL NIL "7bit" 1 1 NIL NIL NIL)| <>
        ~S|("message" "rfc822" NIL NIL NIL "7bit" 900 ("Mon, 1 Jan 2026 00:00:00 +0000" "s" NIL NIL NIL NIL NIL NIL NIL NIL)| <>
        ~S|(("text" "plain" NIL NIL NIL "7bit" 3 1 NIL NIL NIL) "mixed" NIL NIL NIL) 20 NIL ("attachment" ("filename" "fwd.eml")) NIL NIL) "mixed" NIL NIL NIL)|

    assert {:ok, tree} = Structure.parse(raw)
    assert [%{section: "1"}, %{section: "2"} = message] = tree.parts
    assert %{type: "message", subtype: "rfc822", size: 900} = message
    assert message.disposition == {"attachment", %{"filename" => "fwd.eml"}}
    refute Map.has_key?(message, :parts)
  end

  test "trailing reply text is ignored and bad input is an error" do
    assert {:ok, %{section: "1"}} =
             Structure.parse(~S|("text" "plain" NIL NIL NIL "7bit" 1 1) UID 4)| <> "\r\n")

    assert {:error, _} = Structure.parse(~S|("text" "plain" NIL|)
    assert {:error, _} = Structure.parse("")
    assert {:error, _} = Structure.parse("NIL")
    assert {:error, :bad_structure} = Structure.parse(~S|("text")|)
  end

  describe "decode/2" do
    test "base64" do
      assert Structure.decode(Base.encode64("hello world"), "base64") == "hello world"
      assert Structure.decode("aGVs\r\nbG8=\r\n", "base64") == "hello"
    end

    test "quoted-printable" do
      assert Structure.decode("na=C3=AFve =\r\nline", "quoted-printable") == "naïve line"
    end

    test "7bit, 8bit and binary are unchanged" do
      for encoding <- ["7bit", "8bit", "binary", "x-unknown", nil] do
        assert Structure.decode("a=b\r\n", encoding) == "a=b\r\n"
      end
    end
  end

  describe "robustness" do
    test "a multipart without a subtype is an error, not a crash" do
      assert {:error, :bad_structure} = Blop.Structure.parse("(())")
    end

    test "7bit, 8bit and binary bytes are returned exactly" do
      long = String.duplicate("x", 998) <> "\r\nnext"

      for encoding <- ["7bit", "8bit", "binary", "7BIT", nil, "x-unknown"] do
        assert Blop.Structure.decode(long, encoding) == long
      end
    end
  end
end
