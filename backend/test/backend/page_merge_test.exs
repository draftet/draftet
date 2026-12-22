defmodule Backend.PageMergeTest do
  use ExUnit.Case, async: true

  alias Backend.PageMerge
  alias Backend.PageMerge.Conflict

  # A page "page" with text blocks under it, in this order: `%{"a" => "Alpha", ...}` as a list.
  defp page(blocks) do
    ids = Enum.map(blocks, &elem(&1, 0))

    blocks
    |> Map.new(fn {id, text} -> {id, block("page", text)} end)
    |> Map.put("page", %{block(nil, "Page") | "type" => "page", "children" => ids})
  end

  defp block(parent_id, text) do
    %{
      "type" => "text",
      "alive" => true,
      "parent_id" => parent_id,
      "children" => [],
      "properties" => %{},
      "text_spans" => plain(text)
    }
  end

  defp plain(""), do: []
  defp plain(text), do: [%{"insert" => text}]

  defp text(version, id, text), do: put_in(version, [id, "text_spans"], plain(text))
  defp spans(version, id, spans), do: put_in(version, [id, "text_spans"], spans)
  defp children(version, id, ids), do: put_in(version, [id, "children"], ids)
  defp property(version, id, key, value), do: put_in(version, [id, "properties", key], value)

  defp add(version, id, parent_id, text, children),
    do: version |> Map.put(id, block(parent_id, text)) |> children(parent_id, children)

  defp delete(version, id, children),
    do: version |> put_in([id, "alive"], false) |> children("page", children)

  defp move(version, id, parent_id, from: from, to: to) do
    version
    |> put_in([id, "parent_id"], parent_id)
    |> children(elem(from, 0), elem(from, 1))
    |> children(elem(to, 0), elem(to, 1))
  end

  defp merge(base, main, branch, resolutions \\ %{}),
    do: PageMerge.merge(base, main, branch, resolutions)

  defp fields(conflicts), do: Enum.map(conflicts, &{&1.block_id, &1.field})

  defp base, do: page([{"a", "Alpha"}, {"b", "Beta"}, {"c", "Gamma"}])

  describe "fields" do
    test "a change on one side is taken, on both sides the same way too" do
      cases = [
        {base(), property(base(), "a", "checked", true), %{"checked" => true}},
        {property(base(), "a", "checked", true), base(), %{"checked" => true}},
        {property(base(), "a", "checked", true), property(base(), "a", "checked", true),
         %{"checked" => true}},
        {property(base(), "a", "checked", true), property(base(), "a", "color", "red"),
         %{"checked" => true, "color" => "red"}}
      ]

      for {main, branch, properties} <- cases do
        assert {%{"a" => merged}, []} = merge(base(), main, branch)
        assert merged["properties"] == properties
      end
    end

    test "different changes to the same field conflict and keep main's value" do
      main = base() |> property("a", "color", "red") |> put_in(["b", "type"], "heading_1")
      branch = base() |> property("a", "color", "blue") |> put_in(["b", "type"], "quote")

      assert {merged, conflicts} = merge(base(), main, branch)
      assert merged["a"]["properties"] == %{"color" => "red"}
      assert merged["b"]["type"] == "heading_1"

      assert [
               %Conflict{
                 block_id: "a",
                 field: {:property, "color"},
                 base: nil,
                 main: "red",
                 branch: "blue"
               },
               %Conflict{
                 block_id: "b",
                 field: :type,
                 base: "text",
                 main: "heading_1",
                 branch: "quote"
               }
             ] = conflicts
    end

    test "resolutions decide conflicts" do
      main = property(base(), "a", "color", "red")
      branch = property(base(), "a", "color", "blue")

      assert {%{"a" => %{"properties" => %{"color" => "blue"}}}, []} =
               merge(base(), main, branch, %{{"a", {:property, "color"}} => :branch})

      assert {%{"a" => %{"properties" => %{"color" => "red"}}}, []} =
               merge(base(), main, branch, %{{"a", {:property, "color"}} => :main})
    end

    test "a property removed on one side is removed" do
      base = property(base(), "a", "checked", true)
      main = put_in(base, ["a", "properties"], %{})

      assert {%{"a" => %{"properties" => %{}}}, []} = merge(base, main, base)
    end
  end

  describe "place" do
    test "inserts and moves from both sides combine" do
      cases = [
        # New blocks in different places.
        {add(base(), "m", "page", "Main", ~w(a b m c)),
         add(base(), "x", "page", "Branch", ~w(a x b c)), ~w(a x b m c)},
        # New blocks after the same block: the branch's comes first.
        {add(base(), "m", "page", "Main", ~w(a m b c)),
         add(base(), "x", "page", "Branch", ~w(a x b c)), ~w(a x m b c)},
        # A move on one side, a new block on the other: it follows the block it was added after.
        {children(base(), "page", ~w(c a b)), add(base(), "x", "page", "Branch", ~w(a b c x)),
         ~w(c x a b)},
        {add(base(), "m", "page", "Main", ~w(a b c m)), children(base(), "page", ~w(c a b)),
         ~w(c a b m)},
        # Moved on both sides to the same place.
        {children(base(), "page", ~w(c a b)), children(base(), "page", ~w(c a b)), ~w(c a b)}
      ]

      for {main, branch, order} <- cases do
        assert {merged, []} = merge(base(), main, branch)
        assert merged["page"]["children"] == order
      end
    end

    test "an insert after a block deleted on main goes after the nearest earlier sibling left" do
      main = delete(base(), "b", ~w(a c))
      branch = add(base(), "x", "page", "New", ~w(a b x c))

      assert {merged, []} = merge(base(), main, branch)
      assert merged["page"]["children"] == ~w(a x c)
      assert merged["x"]["alive"]
    end

    test "a block moved under another one on the branch and edited on main" do
      main = text(base(), "b", "Beta two")
      branch = move(base(), "b", "a", from: {"page", ~w(a c)}, to: {"a", ~w(b)})

      assert {merged, []} = merge(base(), main, branch)
      assert merged["page"]["children"] == ~w(a c)
      assert merged["a"]["children"] == ~w(b)
      assert merged["b"]["parent_id"] == "a"
      assert merged["b"]["text_spans"] == plain("Beta two")
    end

    test "a block moved on both sides to different places conflicts and stays where main put it" do
      main = move(base(), "c", "a", from: {"page", ~w(a b)}, to: {"a", ~w(c)})
      branch = children(base(), "page", ~w(c a b))

      assert {merged, [conflict]} = merge(base(), main, branch)
      assert merged["page"]["children"] == ~w(a b)
      assert merged["a"]["children"] == ~w(c)

      assert %Conflict{
               block_id: "c",
               field: :place,
               base: %{"parent_id" => "page", "after" => "b"},
               main: %{"parent_id" => "a", "after" => nil},
               branch: %{"parent_id" => "page", "after" => nil}
             } = conflict

      assert {merged, []} = merge(base(), main, branch, %{{"c", :place} => :branch})
      assert merged["page"]["children"] == ~w(c a b)
      assert merged["a"]["children"] == []
      assert merged["c"]["parent_id"] == "page"
    end

    test "moves that would make a block its own ancestor conflict, and main's tree stays" do
      main = move(base(), "a", "b", from: {"page", ~w(b c)}, to: {"b", ~w(a)})
      branch = move(base(), "b", "a", from: {"page", ~w(a c)}, to: {"a", ~w(b)})

      assert {merged, [%Conflict{block_id: "b", field: :place}]} = merge(base(), main, branch)
      assert merged["page"]["children"] == ~w(b c)
      assert merged["b"]["children"] == ~w(a)
      assert merged["a"]["children"] == []
      assert merged["a"]["parent_id"] == "b"
      assert merged["b"]["parent_id"] == "page"
    end

    test "children no version holds stay where they are" do
      base = children(base(), "page", ~w(a table b c))
      main = children(base, "page", ~w(a table b c m)) |> Map.put("m", block("page", "Main"))
      branch = children(base, "page", ~w(table a b c))

      assert {merged, []} = merge(base, main, branch)
      assert merged["page"]["children"] == ~w(table a b c m)
    end

    test "a block left out of a version counts as unchanged in it" do
      main = base() |> text("a", "Alpha two") |> add("m", "page", "Main", ~w(a b c m))
      base_part = Map.take(base(), ~w(page b))
      branch_part = base_part |> text("b", "Beta two") |> add("x", "page", "Offline", ~w(a b x c))

      assert {merged, []} = merge(base_part, main, branch_part)
      assert merged["page"]["children"] == ~w(a b x c m)
      assert merged["a"]["text_spans"] == plain("Alpha two")
      assert merged["b"]["text_spans"] == plain("Beta two")
      assert merged["x"]["text_spans"] == plain("Offline")
    end
  end

  describe "deleting" do
    test "a block deleted on one side and unchanged on the other is deleted" do
      for {main, branch} <- [
            {delete(base(), "b", ~w(a c)), base()},
            {base(), delete(base(), "b", ~w(a c))}
          ] do
        assert {merged, []} = merge(base(), main, branch)
        assert merged["page"]["children"] == ~w(a c)
        refute merged["b"]["alive"]
      end
    end

    test "deleted on main and edited on the branch conflicts and stays deleted" do
      main = delete(base(), "b", ~w(a c))
      branch = text(base(), "b", "Beta two")

      assert {merged, [conflict]} = merge(base(), main, branch)

      assert %Conflict{block_id: "b", field: :alive, base: true, main: false, branch: true} =
               conflict

      refute merged["b"]["alive"]
      assert merged["page"]["children"] == ~w(a c)

      assert {merged, []} = merge(base(), main, branch, %{{"b", :alive} => :branch})
      assert merged["b"]["alive"]
      assert merged["b"]["text_spans"] == plain("Beta two")
      assert merged["page"]["children"] == ~w(a b c)
    end

    test "deleted on the branch and edited on main conflicts and stays" do
      main = property(base(), "b", "checked", true)
      branch = delete(base(), "b", ~w(a c))

      assert {merged, [%Conflict{block_id: "b", field: :alive}]} = merge(base(), main, branch)
      assert merged["b"]["alive"]
      assert merged["page"]["children"] == ~w(a b c)
    end

    test "a block deleted on the branch is deleted on main" do
      branch = delete(base(), "b", ~w(a c))

      assert {merged, []} = merge(base(), base(), branch)
      refute merged["b"]["alive"]
      assert merged["page"]["children"] == ~w(a c)
    end

    test "main has to hold the blocks base holds, so deleted ones don't count as alive" do
      main = base() |> delete("b", ~w(a c)) |> Map.delete("b")

      assert_raise ArgumentError, ~r/"b"/, fn -> merge(base(), main, base()) end
    end

    test "deleted on one side and changed inside on the other conflicts" do
      base = base() |> add("t", "page", "Toggle", ~w(a b c t)) |> add("x", "t", "Inside", ~w(x))
      deleted = delete(base, "t", ~w(a b c))
      edited = text(base, "x", "Inside, edited")

      for {main, branch} <- [{deleted, edited}, {edited, deleted}] do
        assert {merged, [%Conflict{block_id: "t", field: :alive}]} = merge(base, main, branch)
        assert merged["x"]["text_spans"] == plain("Inside, edited")
      end

      assert {merged, []} = merge(base, deleted, edited, %{{"t", :alive} => :branch})
      assert merged["t"]["alive"]
      assert merged["page"]["children"] == ~w(a b c t)

      # A change deeper down counts too, and an unchanged subtree doesn't.
      deeper = base |> add("y", "x", "Deeper", ~w(y))

      assert {_merged, [%Conflict{block_id: "t"}]} =
               merge(deeper, delete(deeper, "t", ~w(a b c)), text(deeper, "y", "Edited"))

      assert {_merged, []} = merge(base, deleted, base)
    end

    test "a block deleted on main gets no children from the branch silently" do
      main = delete(base(), "a", ~w(b c))
      branch = add(base(), "x", "a", "Inside", ~w(x))

      assert {_merged, [%Conflict{block_id: "a", field: :alive}]} = merge(base(), main, branch)
    end
  end

  describe "text" do
    test "changes in different places both apply" do
      cases = [
        {"Meeting on Monday at 10", "Meeting on Friday at 10", "Meeting on Monday at 11",
         "Meeting on Friday at 11"},
        {"One two three", "Zero one two three", "One two three four", "Zero one two three four"},
        {"One two three", "One three", "One two three!", "One three!"},
        {"Call Ada, then Bob.", "Call Ada, then Eve.", "Call Ada now, then Bob.",
         "Call Ada now, then Eve."},
        {"Same", "Same change", "Same change", "Same change"},
        {"", "", "New text", "New text"}
      ]

      for {base_text, main_text, branch_text, merged_text} <- cases do
        base = text(base(), "a", base_text)

        assert {merged, []} =
                 merge(base, text(base, "a", main_text), text(base, "a", branch_text))

        assert merged["a"]["text_spans"] == plain(merged_text)
      end
    end

    test "changes in the same place conflict and keep main's text" do
      cases = [
        {"Meeting on Monday", "Meeting on Friday", "Meeting on Sunday"},
        {"One two", "One and two", "One or two"},
        {"One two", "One", "One three"}
      ]

      for {base_text, main_text, branch_text} <- cases do
        base = text(base(), "a", base_text)
        main = text(base, "a", main_text)

        assert {merged, [conflict]} = merge(base, main, text(base, "a", branch_text))
        assert merged["a"]["text_spans"] == plain(main_text)

        assert %Conflict{block_id: "a", field: :text} = conflict
        assert conflict.base == plain(base_text)
        assert conflict.main == plain(main_text)
        assert conflict.branch == plain(branch_text)
      end
    end

    test "a text conflict can be resolved with edited text" do
      base = text(base(), "a", "Meeting on Monday")
      main = text(base, "a", "Meeting on Friday")
      branch = text(base, "a", "Meeting on Sunday")
      resolved = plain("Meeting on Friday or Sunday")

      assert {%{"a" => %{"text_spans" => ^resolved}}, []} =
               merge(base, main, branch, %{{"a", :text} => {:value, resolved}})
    end
  end

  describe "formatting" do
    test "styles of unchanged text merge per style" do
      bold = %{"bold" => true}
      base = text(base(), "a", "Meeting on Monday at 10")

      main =
        spans(base, "a", [
          %{"insert" => "Meeting", "attributes" => bold},
          %{"insert" => " on Monday at 10"}
        ])

      branch = text(base, "a", "Meeting on Monday at 11")

      assert {merged, []} = merge(base, main, branch)

      assert merged["a"]["text_spans"] == [
               %{"insert" => "Meeting", "attributes" => bold},
               %{"insert" => " on Monday at 11"}
             ]

      italic =
        spans(base, "a", [
          %{"insert" => "Meeting", "attributes" => %{"italic" => true}},
          %{"insert" => " on Monday at 10"}
        ])

      assert {merged, []} = merge(base, main, italic)

      assert merged["a"]["text_spans"] == [
               %{"insert" => "Meeting", "attributes" => %{"bold" => true, "italic" => true}},
               %{"insert" => " on Monday at 10"}
             ]
    end

    test "formatting part of a word merges per character" do
      base = text(base(), "a", "Hello world")

      main =
        spans(base, "a", [
          %{"insert" => "He", "attributes" => %{"bold" => true}},
          %{"insert" => "llo world"}
        ])

      branch = text(base, "a", "Hello world!")

      assert {merged, []} = merge(base, main, branch)

      assert merged["a"]["text_spans"] == [
               %{"insert" => "He", "attributes" => %{"bold" => true}},
               %{"insert" => "llo world!"}
             ]
    end

    test "the same style changed differently on both sides conflicts" do
      link = fn url -> %{"link" => %{"href" => url}} end
      base = text(base(), "a", "Read the docs")

      main =
        spans(base, "a", [
          %{"insert" => "Read the "},
          %{"insert" => "docs", "attributes" => link.("https://a")}
        ])

      branch =
        spans(base, "a", [
          %{"insert" => "Read the "},
          %{"insert" => "docs", "attributes" => link.("https://b")}
        ])

      assert {merged, [%Conflict{block_id: "a", field: :text}]} = merge(base, main, branch)
      assert merged["a"]["text_spans"] == main["a"]["text_spans"]
    end

    test "inserted text keeps the formatting of the side that inserted it" do
      bold = %{"bold" => true}
      base = text(base(), "a", "Bring numbers")
      main = text(base, "a", "Bring numbers today")

      branch =
        spans(base, "a", [
          %{"insert" => "Bring "},
          %{"insert" => "all", "attributes" => bold},
          %{"insert" => " numbers"}
        ])

      assert {merged, []} = merge(base, main, branch)

      assert merged["a"]["text_spans"] == [
               %{"insert" => "Bring "},
               %{"insert" => "all", "attributes" => bold},
               %{"insert" => " numbers today"}
             ]
    end

    test "mentions merge as words, compared by what they mention" do
      mention = fn id ->
        %{"insert" => "￼", "attributes" => %{"mention" => %{"id" => id, "label" => "@#{id}"}}}
      end

      base = text(base(), "a", "Ask about it")

      main =
        spans(base, "a", [%{"insert" => "Ask "}, mention.("ada"), %{"insert" => " about it"}])

      branch = text(base, "a", "Ask about it today")

      assert {merged, []} = merge(base, main, branch)

      assert merged["a"]["text_spans"] == [
               %{"insert" => "Ask "},
               mention.("ada"),
               %{"insert" => " about it today"}
             ]

      other =
        spans(base, "a", [%{"insert" => "Ask "}, mention.("bob"), %{"insert" => " about it"}])

      assert {_merged, [%Conflict{field: :text}]} = merge(base, main, other)
      assert {_merged, []} = merge(base, main, main)
    end
  end

  test "new blocks on either side are kept, and conflicts come ordered by block" do
    main =
      base()
      |> add("m", "page", "Main", ~w(a b c m))
      |> property("c", "color", "red")
      |> property("a", "color", "red")

    branch =
      base()
      |> add("x", "page", "Branch", ~w(x a b c))
      |> property("c", "color", "blue")
      |> property("a", "color", "blue")

    assert {merged, conflicts} = merge(base(), main, branch)
    assert merged["page"]["children"] == ~w(x a b c m)
    assert Map.has_key?(merged, "m") and Map.has_key?(merged, "x")
    assert fields(conflicts) == [{"a", {:property, "color"}}, {"c", {:property, "color"}}]
  end
end
