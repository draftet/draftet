defmodule Backend.PageMerge do
  @moduledoc """
  The three-way merge of a page's blocks: what changed between `base` and `branch` is applied to
  `main`, and changes both sides made differently are conflicts. Used for branch merges, offline
  edits and updating a branch from main.

  Versions are maps of block id to content as history stores it (`Backend.Activities.content/1`):
  plain values, no Loro data, so the merge needs no history. A block `base` or `branch` leaves
  out counts as unchanged in it, so they can hold only the blocks they touched. `main` has to hold
  every block `base` holds, deleted ones included, which a page's blocks as it reads leave out.

  - **Fields** (`type`, each `properties` key): one side's change is taken, the same change on
    both sides too, different changes conflict.
  - **Place** (`parent_id` and the parent's `children`): per parent, the branch's inserted and
    moved blocks go into main's list after the sibling they follow in the branch, or the nearest
    earlier one still there. A block moved on both sides to different places conflicts, as does a
    move that would make a block its own ancestor.
  - **Deleting** (`alive`): a block deleted on one side and changed on the other conflicts, also
    when the change is to a block inside it.
  - **Text** (`text_spans`): diff3 on words, so changes in different places of a block both
    apply and changes in the same place conflict. Unchanged characters merge their formatting
    per style; inserted ones keep the formatting of the side that inserted them. A mention is one
    character carrying its data, so it merges as a word.

  An unresolved conflict keeps main's value. Resolutions (`{block_id, field} => :main | :branch`,
  or `{:value, spans}` for text) decide them on a rerun.
  """

  alias Backend.PageMerge.Conflict

  @type content :: Backend.Activities.content()
  @type version :: %{String.t() => content()}
  @type resolution :: :main | :branch | {:value, term()}
  @type resolutions :: %{{String.t(), Conflict.field()} => resolution()}

  @object_replacement <<0xFFFC::utf8>>

  # The base of a block both sides created.
  @created %{
    "type" => nil,
    "alive" => false,
    "parent_id" => nil,
    "children" => [],
    "properties" => %{},
    "text_spans" => []
  }

  @doc """
  Merges `branch`'s changes since `base` into `main`. Returns every block of the three versions as
  merged, and the unresolved conflicts ordered by block.
  """
  @spec merge(version(), version(), version(), resolutions()) :: {version(), [Conflict.t()]}
  def merge(base, main, branch, resolutions \\ %{}) do
    ids = [base, main, branch] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

    # Deleted blocks aren't in a page as it reads; left out of main, they'd count as alive again.
    case ids |> Enum.reject(&Map.has_key?(main, &1)) |> Enum.filter(&Map.has_key?(base, &1)) do
      [] -> :ok
      missing -> raise ArgumentError, "main lacks blocks base holds: #{inspect(missing)}"
    end

    versions = %{
      base: base,
      main: Map.merge(base, main),
      branch: Map.merge(base, branch),
      resolutions: resolutions
    }

    moved = %{main: moved(versions, :main), branch: moved(versions, :branch)}

    {fields, field_conflicts} =
      Enum.map_reduce(ids, [], fn id, conflicts ->
        {content, new} = merge_fields(id, versions, moved)
        {{id, content}, new ++ conflicts}
      end)

    fields = Map.new(fields)
    {wins, parents, place_conflicts} = places(ids, versions, moved)

    blocks =
      Map.new(ids, fn id ->
        content = %{
          fields[id]
          | "parent_id" => parents[id],
            "children" => children(id, versions, fields, wins, parents)
        }

        {id, content}
      end)

    conflicts = Enum.sort_by(field_conflicts ++ place_conflicts, &{&1.block_id, &1.field})
    {blocks, conflicts}
  end

  ## Fields

  defp merge_fields(id, versions, moved) do
    case {versions.base[id], versions.main[id], versions.branch[id]} do
      {nil, main, nil} -> {main, []}
      {nil, nil, branch} -> {branch, []}
      {nil, main, branch} -> merge_fields(id, @created, main, branch, versions, moved)
      {base, main, branch} -> merge_fields(id, base, main, branch, versions, moved)
    end
  end

  defp merge_fields(id, base, main, branch, versions, moved) do
    {type, type_conflicts} =
      decide(id, :type, base["type"], main["type"], branch["type"], versions.resolutions)

    {properties, property_conflicts} = merge_properties(id, base, main, branch, versions)

    {spans, text_conflicts} =
      decide(
        id,
        :text,
        base["text_spans"] || [],
        main["text_spans"] || [],
        branch["text_spans"] || [],
        versions.resolutions,
        &merge_text/3
      )

    {alive, alive_conflicts} = merge_alive(id, base, main, branch, versions, moved)

    content = %{
      main
      | "type" => type,
        "alive" => alive,
        "properties" => properties,
        "text_spans" => spans
    }

    {content, type_conflicts ++ property_conflicts ++ text_conflicts ++ alive_conflicts}
  end

  defp merge_properties(id, base, main, branch, versions) do
    [base, main, branch] = Enum.map([base, main, branch], &(&1["properties"] || %{}))
    keys = [base, main, branch] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort()

    {values, conflicts} =
      Enum.map_reduce(keys, [], fn key, conflicts ->
        {value, new} =
          decide(id, {:property, key}, base[key], main[key], branch[key], versions.resolutions)

        {{key, value}, new ++ conflicts}
      end)

    {for({key, value} <- values, value != nil, into: %{}, do: {key, value}), conflicts}
  end

  # Deleted on one side and changed on the other, the block or anything inside it, is a conflict;
  # otherwise `alive` merges as a field.
  defp merge_alive(id, base, main, branch, versions, moved) do
    deleted? = fn side -> base["alive"] and not side["alive"] end

    changed? = fn name ->
      side = versions[name][id]

      MapSet.member?(moved[name], id) or
        Map.drop(side, ["alive", "parent_id"]) != Map.drop(base, ["alive", "parent_id"]) or
        Enum.any?(descendants(versions[name], id), &changed_block?(versions, moved, name, &1))
    end

    if (deleted?.(main) and changed?.(:branch)) or (deleted?.(branch) and changed?.(:main)) do
      resolve(id, :alive, base["alive"], main["alive"], branch["alive"], versions.resolutions)
    else
      decide(id, :alive, base["alive"], main["alive"], branch["alive"], versions.resolutions)
    end
  end

  defp changed_block?(versions, moved, name, id),
    do: MapSet.member?(moved[name], id) or versions[name][id] != versions.base[id]

  # The blocks under `id` in a version, down to the ones it doesn't hold.
  defp descendants(version, id, seen \\ MapSet.new()) do
    version
    |> children(id)
    |> Enum.filter(&(Map.has_key?(version, &1) and not MapSet.member?(seen, &1)))
    |> Enum.flat_map(&[&1 | descendants(version, &1, MapSet.put(seen, id))])
  end

  # One side's change, or the same change on both; otherwise `merge`'s result, or a conflict.
  defp decide(id, field, base, main, branch, resolutions, merge \\ fn _, _, _ -> :conflict end) do
    with :conflict <- three_way(base, main, branch),
         :conflict <- merge.(base, main, branch) do
      resolve(id, field, base, main, branch, resolutions)
    else
      {:ok, value} -> {value, []}
    end
  end

  defp three_way(base, main, branch) do
    cond do
      main == branch -> {:ok, main}
      main == base -> {:ok, branch}
      branch == base -> {:ok, main}
      true -> :conflict
    end
  end

  defp resolve(id, field, base, main, branch, resolutions) do
    case Map.get(resolutions, {id, field}) do
      :main -> {main, []}
      :branch -> {branch, []}
      {:value, value} -> {value, []}
      nil -> {main, [conflict(id, field, base, main, branch)]}
    end
  end

  defp conflict(id, field, base, main, branch),
    do: %Conflict{block_id: id, field: field, base: base, main: main, branch: branch}

  ## Place

  # The blocks a side moved: inserted into a list (new, moved within or into it, or restored), or
  # given another parent.
  defp moved(versions, side) do
    inserted =
      for {parent_id, _content} <- versions[side],
          {id, _after} <-
            inserts(children(versions.base, parent_id), children(versions[side], parent_id)),
          into: MapSet.new(),
          do: id

    reparented =
      for {id, content} <- versions[side],
          content["parent_id"] != (versions.base[id] || %{})["parent_id"],
          into: MapSet.new(),
          do: id

    MapSet.union(inserted, reparented)
  end

  # Which blocks take their place from the branch, every block's parent, and the conflicts. The
  # branch's place wins when only it moved the block, or both moved it to the same place.
  defp places(ids, versions, moved) do
    {wins, conflicts} =
      Enum.reduce(ids, {MapSet.new(), []}, fn id, {wins, conflicts} ->
        main? = MapSet.member?(moved.main, id)
        branch? = MapSet.member?(moved.branch, id)
        same? = place(versions.main, id) == place(versions.branch, id)

        cond do
          not branch? -> {wins, conflicts}
          not main? or same? -> {MapSet.put(wins, id), conflicts}
          versions.resolutions[{id, :place}] == :branch -> {MapSet.put(wins, id), conflicts}
          versions.resolutions[{id, :place}] == :main -> {wins, conflicts}
          true -> {wins, [place_conflict(id, versions) | conflicts]}
        end
      end)

    parents = Map.new(ids, &{&1, parent(&1, versions, wins)})
    break_cycles(ids, versions, wins, parents, conflicts)
  end

  defp parent(id, versions, wins) do
    if MapSet.member?(wins, id),
      do: versions.branch[id]["parent_id"],
      else: (versions.main[id] || versions.branch[id])["parent_id"]
  end

  # Moves on both sides can make a block its own ancestor; the branch's move then gives way.
  defp break_cycles(ids, versions, wins, parents, conflicts) do
    case Enum.find(ids, &(MapSet.member?(wins, &1) and ancestor?(parents, &1, parents[&1]))) do
      nil ->
        {wins, parents, conflicts}

      id ->
        wins = MapSet.delete(wins, id)
        parents = Map.put(parents, id, parent(id, versions, wins))

        conflicts = [
          place_conflict(id, versions)
          | Enum.reject(conflicts, &(&1.block_id == id and &1.field == :place))
        ]

        break_cycles(ids, versions, wins, parents, conflicts)
    end
  end

  defp ancestor?(parents, id, current, seen \\ MapSet.new())
  defp ancestor?(_parents, id, id, _seen), do: true
  defp ancestor?(_parents, _id, nil, _seen), do: false

  defp ancestor?(parents, id, current, seen) do
    not MapSet.member?(seen, current) and
      ancestor?(parents, id, parents[current], MapSet.put(seen, current))
  end

  defp place_conflict(id, versions) do
    conflict(
      id,
      :place,
      place(versions.base, id),
      place(versions.main, id),
      place(versions.branch, id)
    )
  end

  # Where a block is in a version: its parent and the sibling it follows.
  defp place(version, id) do
    case version[id] do
      nil ->
        nil

      %{"parent_id" => parent_id} ->
        siblings = children(version, parent_id)
        before = Enum.take_while(siblings, &(&1 != id))
        listed? = length(before) < length(siblings)
        %{"parent_id" => parent_id, "after" => if(listed?, do: List.last(before))}
    end
  end

  # The block's merged children: main's list with the branch's moves and inserts applied, then
  # only the blocks that end up alive under it. Ids none of the versions hold stay as they are.
  defp children(parent_id, versions, fields, wins, parents) do
    base = children(versions.base, parent_id)
    main = children(versions.main, parent_id)
    branch = children(versions.branch, parent_id)
    known? = &Map.has_key?(fields, &1)
    belongs? = &(fields[&1]["alive"] and parents[&1] == parent_id)

    list =
      base
      |> Enum.reject(&(known?.(&1) or &1 in branch))
      |> Enum.reduce(main, &List.delete(&2, &1))

    list =
      Enum.reduce(inserts(base, branch), list, fn {id, _after}, list ->
        if MapSet.member?(wins, id) and parents[id] == parent_id,
          do: insert(List.delete(list, id), id, branch),
          else: list
      end)

    list = list |> Enum.uniq() |> Enum.filter(&(not known?.(&1) or belongs?.(&1)))

    # Blocks that belong here but no list put here, like one kept alive against a delete.
    (base ++ main ++ branch)
    |> Enum.uniq()
    |> Enum.filter(&(known?.(&1) and belongs?.(&1) and &1 not in list))
    |> Enum.reduce(list, fn id, list ->
      side =
        if MapSet.member?(wins, id) and id in branch,
          do: branch,
          else: Enum.find([main, branch, base], &(id in &1))

      insert(list, id, side)
    end)
  end

  defp children(version, parent_id), do: (version[parent_id] || %{})["children"] || []

  # Puts `id` after the nearest sibling before it in `side` that's in `list`, else first.
  defp insert(list, id, side) do
    side
    |> Enum.take_while(&(&1 != id))
    |> Enum.reverse()
    |> Enum.find(&(&1 in list))
    |> case do
      nil ->
        [id | list]

      after_id ->
        {before, [^after_id | rest]} = Enum.split_while(list, &(&1 != after_id))
        before ++ [after_id, id | rest]
    end
  end

  # The ids `new` inserted compared to `old`, each with the id it follows (`nil`: first).
  defp inserts(old, new) do
    old
    |> List.myers_difference(new)
    |> Enum.flat_map_reduce(nil, fn
      {:eq, ids}, _after -> {[], List.last(ids)}
      {:del, _ids}, after_id -> {[], after_id}
      {:ins, ids}, after_id -> {Enum.zip(ids, [after_id | Enum.drop(ids, -1)]), List.last(ids)}
    end)
    |> elem(0)
  end

  ## Text

  # diff3 on words: between words all three versions share, a part only one side changed takes
  # that side's, a part both changed the same way takes it once, anything else conflicts.
  defp merge_text(base, main, branch) do
    [base, main, branch] = Enum.map([base, main, branch], &(&1 |> tokens() |> List.to_tuple()))
    to_main = matches(base, main)
    to_branch = matches(base, branch)

    stable =
      for i <- 0..(tuple_size(base) - 1)//1,
          j <- [to_main[i]],
          k <- [to_branch[i]],
          j != nil and k != nil,
          do: {i, j, k}

    ends = {tuple_size(base), tuple_size(main), tuple_size(branch)}

    (stable ++ [ends])
    |> Enum.reduce_while({{0, 0, 0}, []}, fn {i, j, k} = stop,
                                             {{from_i, from_j, from_k}, chars} ->
      parts = {slice(base, from_i, i), slice(main, from_j, j), slice(branch, from_k, k)}

      with {:ok, merged} <- merge_part(parts),
           {:ok, word} <-
             if(stop == ends, do: {:ok, []}, else: merge_word(base, main, branch, stop)) do
        {:cont, {{i + 1, j + 1, k + 1}, [word, merged | chars]}}
      else
        :conflict -> {:halt, :conflict}
      end
    end)
    |> case do
      :conflict -> :conflict
      {_at, chars} -> {:ok, chars |> Enum.reverse() |> List.flatten() |> spans()}
    end
  end

  defp merge_part({base, main, branch}) do
    [base_keys, main_keys, branch_keys] =
      Enum.map([base, main, branch], &Enum.map(&1, fn {key, _} -> key end))

    cond do
      main_keys == base_keys and branch_keys == base_keys ->
        [base, main, branch]
        |> Enum.zip()
        |> Enum.reduce_while({:ok, []}, fn words, {:ok, chars} ->
          case merge_formatting(words) do
            {:ok, word} -> {:cont, {:ok, [chars, word]}}
            :conflict -> {:halt, :conflict}
          end
        end)

      main_keys == base_keys ->
        {:ok, chars(branch)}

      branch_keys == base_keys ->
        {:ok, chars(main)}

      main_keys == branch_keys ->
        {:ok, chars(main)}

      true ->
        :conflict
    end
  end

  defp merge_word(base, main, branch, {i, j, k}),
    do: merge_formatting({elem(base, i), elem(main, j), elem(branch, k)})

  # A word's characters with each style merged three-way.
  defp merge_formatting({{_, base}, {_, main}, {_, branch}}) do
    Enum.zip([base, main, branch])
    |> Enum.reduce_while({:ok, []}, fn {{char, base}, {_, main}, {_, branch}}, {:ok, chars} ->
      keys = [base, main, branch] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

      Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, attributes} ->
        case three_way(base[key], main[key], branch[key]) do
          {:ok, value} -> {:cont, {:ok, put_present(attributes, key, value)}}
          :conflict -> {:halt, :conflict}
        end
      end)
      |> case do
        {:ok, attributes} -> {:cont, {:ok, [{char, attributes} | chars]}}
        :conflict -> {:halt, :conflict}
      end
    end)
    |> case do
      {:ok, chars} -> {:ok, Enum.reverse(chars)}
      :conflict -> :conflict
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # Base token index => other version's token index, for the tokens a diff keeps.
  defp matches(old, new) do
    old
    |> keys()
    |> List.myers_difference(keys(new))
    |> Enum.reduce({%{}, 0, 0}, fn
      {:eq, keys}, {matches, i, j} ->
        n = length(keys)
        {Enum.reduce(0..(n - 1), matches, &Map.put(&2, i + &1, j + &1)), i + n, j + n}

      {:del, keys}, {matches, i, j} ->
        {matches, i + length(keys), j}

      {:ins, keys}, {matches, i, j} ->
        {matches, i, j + length(keys)}
    end)
    |> elem(0)
  end

  defp keys(tokens), do: tokens |> Tuple.to_list() |> Enum.map(fn {key, _chars} -> key end)

  defp slice(tokens, from, to), do: for(i <- from..(to - 1)//1, do: elem(tokens, i))

  defp chars(tokens), do: Enum.flat_map(tokens, fn {_key, chars} -> chars end)

  # Words, runs of whitespace, and single punctuation marks and embedded characters, as
  # `{key, [{char, attributes}]}`. Words compare by text, embeds by their data.
  defp tokens(spans) do
    spans
    |> Enum.flat_map(fn span ->
      attributes = span["attributes"] || %{}
      for char <- String.codepoints(span["insert"]), do: {char, attributes}
    end)
    |> Enum.chunk_while(
      [],
      fn {char, attributes} = item, run ->
        class = class(char, attributes)

        case run do
          [{previous, previous_attributes} | _] when class in [:word, :space] ->
            if class(previous, previous_attributes) == class,
              do: {:cont, [item | run]},
              else: {:cont, Enum.reverse(run), [item]}

          [] ->
            {:cont, [item]}

          _run ->
            {:cont, Enum.reverse(run), [item]}
        end
      end,
      fn
        [] -> {:cont, []}
        run -> {:cont, Enum.reverse(run), []}
      end
    )
    |> Enum.map(&token/1)
  end

  defp token([{char, attributes}] = chars)
       when char == @object_replacement or is_map_key(attributes, "mention"),
       do: {{:embed, char, attributes["mention"]}, chars}

  defp token(chars), do: {Enum.map_join(chars, &elem(&1, 0)), chars}

  defp class(char, attributes) do
    cond do
      char == @object_replacement or Map.has_key?(attributes, "mention") -> :embed
      String.trim(char) == "" -> :space
      String.match?(char, ~r/^[\p{L}\p{N}\p{M}_]$/u) -> :word
      true -> :mark
    end
  end

  # Neighbouring characters with the same formatting become one span.
  defp spans(chars) do
    chars
    |> Enum.chunk_by(&elem(&1, 1))
    |> Enum.map(fn [{_, attributes} | _] = run ->
      insert = Enum.map_join(run, &elem(&1, 0))

      if attributes == %{},
        do: %{"insert" => insert},
        else: %{"insert" => insert, "attributes" => attributes}
    end)
  end
end
