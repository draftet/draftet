defmodule Backend.Agents.Tools do
  @moduledoc """
  The tools of the Draftet MCP server (`BackendWeb.AgentMcpController`).

  Permissions follow the agent's `access_mode`:
    * `"shared"` — team agent: reaches only its own explicit shares/groups (+ session grants).
    * `"owner_read"` — personal AI: read-only up to its active `owner_id`'s permissions.
    * `"owner_suggest"` — personal AI: read up to `owner_id`, edits only via suggestion branches.
    * `"owner_edit"` — personal AI: read & edit up to `owner_id`'s permissions.

  In a session (`N-Session-Id`), actions are always additionally capped by the turn's person
  (`turn_prompter`), and every write is recorded in edit history with the agent user as actor.
  """

  import Ecto.Query

  alias Backend.Agents.Agent
  alias Backend.Blocks.Block
  alias Backend.Tables.{CellValue, Field, Row, RowQuery}
  alias Backend.{Apps, Authz, Blocks, Branches, Functions, PageWrites, Permissions, Repo, Tables, TextCrdt, Workspaces}

  @text_types ~w(text heading_1 heading_2 heading_3 bullet_list numbered_list todo quote code callout)
  @rich_block_types ~w(html app_embed database_view)
  @addable_block_types @text_types ++ @rich_block_types
  @creatable_field_types ~w(text number boolean datetime select status multi_select person file)
  @table_view_types ~w(grid board list calendar gallery timeline html)
  @protected_block_types [:page, :table, :table_view, :database, :database_view, :conversation, :agent, :app, :app_embed]
  @max_blocks_per_call 100
  @max_html_block_bytes 200_000
  @max_html_view_bytes 2_097_152

  def list(opts \\ []) do
    in_session? = Keyword.get(opts, :in_session?, true)

    base_tools = [
      %{
        name: "read_page",
        description:
          "Reads a page of the Draftet workspace: its title and its blocks in order, each with its id and type. Child pages, tables, and apps are listed with their ids.",
        inputSchema: %{
          type: "object",
          properties: %{page_id: %{type: "string", description: "The page's id."}},
          required: ["page_id"]
        }
      },
      %{
        name: "list_workspace",
        description:
          "Lists accessible pages, tables, and apps in the workspace ordered by most recently updated. Use this first to discover existing tables, apps, and pages without guessing search keywords.",
        inputSchema: %{
          type: "object",
          properties: %{
            type: %{
              type: "string",
              enum: ["all", "page", "table", "app"],
              description: "Optional filter by item type (default 'all')."
            },
            limit: %{
              type: "integer",
              description: "Maximum items to return (1..50, default 30)."
            }
          }
        }
      },
      %{
        name: "search_pages",
        description:
          "Finds pages, tables, and apps in the Draftet workspace whose title contains the query (pass an empty string to list recent accessible items).",
        inputSchema: %{
          type: "object",
          properties: %{
            query: %{type: "string"},
            type: %{
              type: "string",
              enum: ["all", "page", "table", "app"],
              description: "Optional filter by item type (default 'all')."
            }
          },
          required: ["query"]
        }
      },
      %{
        name: "create_page",
        description:
          "Creates a new page inside `parent_page_id` (or in your owner's private space when omitted for a personal agent), optionally with initial blocks.",
        inputSchema: %{
          type: "object",
          properties: %{
            title: %{type: "string", description: "The new page's title."},
            parent_page_id: %{
              type: "string",
              description: "Optional parent page id to nest the new page under."
            },
            blocks: %{
              type: "array",
              items: block_input_schema()
            }
          },
          required: ["title"]
        }
      },
      %{
        name: "add_blocks",
        description:
          "Adds blocks to a page of the Draftet workspace, after `after_block_id` or at the end. Supports text blocks (#{Enum.join(@text_types, ", ")}) as well as rich UI blocks: `html` (sandboxed zero-network HTML/JS widget using `html`), `app_embed` (embeds a Draftet App UI entry on the page using `app_id`, optional `entry`, optional `props`), and `database_view` (embeds a table view using `view_id`). Put each paragraph or list item in its own block.",
        inputSchema: %{
          type: "object",
          properties: %{
            page_id: %{type: "string"},
            after_block_id: %{type: "string", description: "Insert after this block of the page."},
            blocks: %{
              type: "array",
              items: block_input_schema()
            }
          },
          required: ["page_id", "blocks"]
        }
      },
      %{
        name: "update_block",
        description:
          "Replaces the text of a text/list/heading/todo/code/callout block, or replaces `html` on an existing `html` block (cannot overwrite pages, tables, or apps).",
        inputSchema: %{
          type: "object",
          properties: %{
            block_id: %{type: "string"},
            text: %{type: "string"},
            html: %{type: "string", description: "For `html` blocks: replacement HTML/CSS/JS string (up to 200 KB)."},
            type: %{type: "string", enum: @text_types},
            checked: %{type: "boolean", description: "For todo blocks."},
            language: %{type: "string", description: "For code blocks."}
          },
          required: ["block_id"]
        }
      },
      %{
        name: "delete_block",
        description:
          "Deletes a content block on a page (cannot delete pages, tables, apps, or agents).",
        inputSchema: %{
          type: "object",
          properties: %{block_id: %{type: "string"}},
          required: ["block_id"]
        }
      },
      %{
        name: "suggest_page_changes",
        description:
          "Creates a reviewable suggestion branch on a page and applies edits to the copy so a human can review the diff and merge or discard in Draftet. Works from standalone MCP as well as suggest-only agents.",
        inputSchema: %{
          type: "object",
          properties: %{
            page_id: %{type: "string", description: "The target page's id."},
            summary: %{type: "string", description: "Short description of the suggested change."},
            changes: %{
              type: "array",
              description: "Ordered list of changes to apply to the suggestion branch copy.",
              items: %{
                type: "object",
                properties: %{
                  op: %{type: "string", enum: ["add", "update", "delete"]},
                  block_id: %{
                    type: "string",
                    description: "Original block id on the page (for update/delete)."
                  },
                  after_block_id: %{
                    type: "string",
                    description: "Original block id to insert after (optional, for add)."
                  },
                  type: %{type: "string", enum: @text_types},
                  text: %{type: "string"},
                  checked: %{type: "boolean"},
                  language: %{type: "string"}
                },
                required: ["op"]
              }
            }
          },
          required: ["page_id", "changes"]
        }
      },
      %{
        name: "get_table",
        description:
          "Reads a table's schema: its title, whether row pages are enabled, all fields (with types and select/status option names), all views (with ids and view types), and optionally a preview of recent rows.",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string", description: "The table's id."},
            include_rows: %{type: "boolean", description: "Include up to 20 rows (default false)."}
          },
          required: ["table_id"]
        }
      },
      %{
        name: "create_table",
        description:
          "Creates a new table inside `parent_page_id` (or in your owner's private space when omitted for a personal agent), with optional initial fields/columns and options.",
        inputSchema: %{
          type: "object",
          properties: %{
            title: %{type: "string", description: "The new table's title."},
            parent_page_id: %{
              type: "string",
              description: "Optional parent page id to nest the new table under."
            },
            pages_enabled: %{
              type: "boolean",
              description: "Whether each row gets its own sub-page (default true; set false for compact data/log tables)."
            },
            fields: %{
              type: "array",
              description: "Optional custom columns to add (a `Name` title column is created automatically).",
              items: %{
                type: "object",
                properties: %{
                  name: %{type: "string"},
                  type: %{type: "string", enum: @creatable_field_types},
                  options: %{
                    type: "array",
                    items: %{type: "string"},
                    description: "Option labels for select, status, or multi_select fields."
                  }
                },
                required: ["name", "type"]
              }
            }
          },
          required: ["title"]
        }
      },
      %{
        name: "create_table_view",
        description:
          "Adds a new view tab to a table (`grid`, `board`, `list`, `calendar`, `gallery`, `timeline`, or custom `html`). " <>
            "For `view_type: \"html\"`, supply self-contained zero-network HTML/CSS/JS using `window.table.onChange(({ rows, fields, people, hasMore, canEdit }) => ...)`, " <>
            "`window.table.query({ filter, orderBy, limit, cursor })`, `window.table.subscribe(opts, cb)`, `createRow(values)`, `updateRow(id, values)`, `deleteRow(id)`, `openRow(id)`, and `window.table.theme` / `window.table.onThemeChange(cb)`. " <>
            "Built-in Draftet styles apply automatically to semantic HTML plus `button[data-variant=primary|secondary|ghost|danger]`, `data-card`, `data-tabs`, and `data-badge[data-tone=gray|brown|orange|yellow|green|blue|purple|pink|red]`.",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string", description: "The target table's id."},
            name: %{type: "string", description: "View tab name (e.g. 'Kanban', 'Overview', 'Custom Dashboard')."},
            view_type: %{type: "string", enum: @table_view_types},
            html: %{type: "string", description: "Required for `view_type: \"html\"`: self-contained HTML/CSS/JS (up to 2 MB)."},
            group_by_field: %{type: "string", description: "Optional field name for `board` views."},
            date_field: %{type: "string", description: "Optional date field name for `calendar` or `timeline` views."},
            end_date_field: %{type: "string", description: "Optional end-date field name for `calendar` or `timeline` views."},
            card_size: %{type: "string", enum: ["small", "medium", "large"], description: "Optional card size for `gallery` views."}
          },
          required: ["table_id", "name", "view_type"]
        }
      },
      %{
        name: "update_table_view",
        description:
          "Updates an existing view on a table (rename it, switch its `view_type`, or update its custom `html`).",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string"},
            view_id: %{type: "string"},
            name: %{type: "string"},
            view_type: %{type: "string", enum: @table_view_types},
            html: %{type: "string", description: "Custom HTML/CSS/JS for `html` views (up to 2 MB)."}
          },
          required: ["table_id", "view_id"]
        }
      },
      %{
        name: "query_table",
        description:
          "Queries rows of a table using friendly field names and option names. Returns JSON rows with `_id`, `Name`, and field values.",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string"},
            search: %{type: "string", description: "Optional substring search on row title/text."},
            filters: %{
              type: "array",
              description: "Optional list of { field, op, value } filters using field names.",
              items: %{
                type: "object",
                properties: %{
                  field: %{type: "string"},
                  op: %{
                    type: "string",
                    description:
                      "equals, not_equals, contains, starts_with, greater_than, greater_than_or_equal, less_than, less_than_or_equal, is_empty, is_not_empty"
                  },
                  value: %{}
                },
                required: ["field", "op"]
              }
            },
            sort_field: %{type: "string", description: "Optional field name to sort by."},
            sort_direction: %{type: "string", enum: ["asc", "desc"]},
            limit: %{type: "integer", description: "Rows to return (1..100, default 25)."},
            cursor: %{type: "string"}
          },
          required: ["table_id"]
        }
      },
      %{
        name: "create_table_row",
        description:
          "Creates a new row in a table using friendly field names (and option names for select/status/multi_select).",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string"},
            values: %{
              type: "object",
              description: "Map of field name => value (e.g. {\"Name\": \"Login bug\", \"Status\": \"Open\"})."
            }
          },
          required: ["table_id", "values"]
        }
      },
      %{
        name: "update_table_row",
        description:
          "Updates one or more cells of an existing table row using friendly field names and option names.",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string"},
            row_id: %{type: "string"},
            values: %{type: "object", description: "Map of field name => new value."}
          },
          required: ["table_id", "row_id", "values"]
        }
      },
      %{
        name: "delete_table_row",
        description: "Deletes a row from a table.",
        inputSchema: %{
          type: "object",
          properties: %{
            table_id: %{type: "string"},
            row_id: %{type: "string"}
          },
          required: ["table_id", "row_id"]
        }
      },
      %{
        name: "list_app_functions",
        description: "Lists an app's callable public and app functions and its bound tables.",
        inputSchema: %{
          type: "object",
          properties: %{app_id: %{type: "string"}},
          required: ["app_id"]
        }
      },
      %{
        name: "call_app_function",
        description:
          "Calls an app's public or app query, mutation, or action (internal functions are never callable via MCP).",
        inputSchema: %{
          type: "object",
          properties: %{
            app_id: %{type: "string"},
            name: %{type: "string", description: "Function name (e.g. 'responses:list')."},
            kind: %{type: "string", enum: ["query", "mutation", "action"]},
            args: %{type: "object", description: "Arguments object."}
          },
          required: ["app_id", "name", "kind"]
        }
      }
    ]

    session_tools = [
      %{
        name: "show_html",
        description:
          "Shows a finished HTML page (a chart, diagram, table or mockup) in this session, to everyone who can see it. " <>
            "Use it when a page shows something more clearly than text; don't restate what it shows in your reply. " <>
            "The page runs in a sandbox without network access: put all CSS and JavaScript inline, and images as data: URLs. " <>
            "It is as wide as the reply (about 720px, 360px on phones) and on the session's background: " <>
            "no background, outer card, border, title banner or side padding on html, body or the outer element; fluid widths. " <>
            "Let the content set the height: no vh units and no height:100% on html or body. Give charts fixed pixel heights. " <>
            "Use the theme's CSS variables, not fixed colors: --background, --foreground, --muted, --card, --popover, " <>
            "--secondary, --border, --border-subtle, --border-faint, --ring, --primary, --accent, --destructive, --warning, --success, --info, --code-background " <>
            "(most have a matching -foreground; accent, destructive and warning also have -surface), --shadow-sm, --shadow-md, --chart-1 to --chart-6, " <>
            "--radius, --font-sans, --font-mono. " <>
            "Built-in zero-specificity styles already style semantic HTML (`h1`-`h3`, `button`, `input`, `select`, `table`, `code`, `pre`) plus primitives: " <>
            "`button[data-variant=primary|secondary|ghost|danger]`, `data-card`, `data-tabs` (`aria-selected=\"true\"`), and `data-badge data-tone=\"gray|brown|orange|yellow|green|blue|purple|pink|red\"`. " <>
            "Use `window.draftetTheme` ('light' | 'dark') and `window.onThemeChange(cb)` if drawing canvas/SVG charts.",
        inputSchema: %{
          type: "object",
          properties: %{
            title: %{type: "string", description: "What the page shows, in a few words."},
            html: %{type: "string", description: "The page, up to 512 KB."},
            height: %{
              type: "integer",
              description: "The page's height in CSS pixels, 80 to 2000, until it has loaded."
            }
          },
          required: ["title", "html", "height"]
        }
      },
      %{
        name: "request_page",
        description:
          "Asks the person you work for in the session to let you read a page or table you can't, by its id. They answer later; their answer comes as a message.",
        inputSchema: %{
          type: "object",
          properties: %{page_id: %{type: "string"}},
          required: ["page_id"]
        }
      }
    ]

    if in_session?, do: base_tools ++ session_tools, else: base_tools
  end

  defp block_input_schema do
    %{
      type: "object",
      properties: %{
        type: %{type: "string", enum: @addable_block_types},
        text: %{type: "string", description: "Required for text/heading/list/todo/quote/code/callout blocks."},
        checked: %{type: "boolean", description: "For `todo` blocks."},
        language: %{type: "string", description: "For `code` blocks."},
        html: %{type: "string", description: "For `html` blocks: self-contained zero-network HTML/CSS/JS (up to 200 KB)."},
        app_id: %{type: "string", description: "For `app_embed` blocks: target App id."},
        entry: %{type: "string", description: "For `app_embed` blocks: UI entry name (default 'main')."},
        props: %{type: "object", description: "For `app_embed` blocks: optional JSON props passed as `window.app.props`."},
        view_id: %{type: "string", description: "For `database_view` blocks: target `table_view` id."}
      },
      required: ["type"]
    }
  end

  @doc """
  Runs a tool as the agent's user: `{:ok, text}` or `{:error, text}`.
  Accepts either `(agent_user, session, name, args)` or `(agent, agent_user, session, name, args)`.
  """
  def call(agent_user, session, name, args) do
    agent = Repo.get(Agent, agent_user.id)
    call(agent, agent_user, session, name, args)
  end

  def call(_agent, _agent_user, :unknown, _name, _args),
    do: {:error, "No such session of yours: check N-Session-Id."}

  def call(_agent, _agent_user, %Backend.Agents.Session{finished_at: %DateTime{}}, _name, _args),
    do: {:error, "This session is finished; it reopens when someone writes in it."}

  def call(agent, agent_user, session, name, args) do
    {origin, person} =
      case session do
        %Backend.Agents.Session{} ->
          {"agent:#{session.id}", Backend.Agents.turn_prompter(session)}

        _ ->
          {"agent:#{agent_user.id}", nil}
      end

    access_mode = (agent && agent.access_mode) || "shared"

    # Autonomous sessions (e.g. table triggers where started_by == agent_id and no human prompted)
    # never inherit a human owner's personal permissions — they run strictly with the agent's own
    # shared/group access.
    autonomous? =
      match?(%Backend.Agents.Session{}, session) and
        session.started_by == agent_user.id and is_nil(person)

    owner = if agent && not autonomous?, do: Backend.Agents.active_owner(agent), else: nil

    run(name, args || %{}, %{
      workspace_id: agent_user.workspace_id,
      agent: agent,
      access_mode: access_mode,
      owner: owner,
      user: agent_user,
      for: person,
      session: session,
      origin: origin
    })
  rescue
    error -> {:error, Exception.message(error)}
  end

  ## Page tools

  defp run("read_page", %{"page_id" => page_id}, context) do
    with {:ok, page} <- viewable_block(context, page_id) do
      reader = effective_reader(context, page)

      blocks =
        Blocks.list_authorized_page_subtree_changed(reader, page.workspace_id, page.id)
        |> for_person(context)

      by_id = blocks |> Enum.filter(& &1.alive) |> Map.new(&{&1.id, &1})
      lines = outline(page.children, by_id, 0)

      {:ok,
       Enum.join(
         [
           "# #{page.text}",
           "page id: #{page.id}",
           "" | if(lines == [], do: ["(empty page)"], else: lines)
         ],
         "\n"
       )}
    end
  end

  defp run("list_workspace", args, context) do
    limit = clamp_limit(args["limit"], 30, 50)
    types = filter_block_types(args["type"])

    items =
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^context.workspace_id and b.alive and
              b.type in ^types,
          order_by: [desc: b.updated_at],
          limit: 120
      )
      |> reachable_pages(context)
      |> for_person(context)
      |> Enum.take(limit)
      |> Enum.map(fn b ->
        %{
          id: b.id,
          type: Atom.to_string(b.type),
          title: b.text || "",
          parentId: b.parent_id,
          spaceId: b.space_id,
          updatedAt: b.updated_at
        }
      end)

    {:ok, Jason.encode!(%{items: items, count: length(items)})}
  end

  defp run("search_pages", %{"query" => query} = args, context) when is_binary(query) do
    pattern = "%" <> String.replace(query, ["%", "_", "\\"], &"\\#{&1}") <> "%"
    types = filter_block_types(args["type"])

    pages =
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^context.workspace_id and b.alive and
              b.type in ^types and ilike(b.text, ^pattern),
          order_by: [desc: b.updated_at],
          limit: 80
      )
      |> reachable_pages(context)
      |> for_person(context)
      |> Enum.take(25)

    {:ok,
     if(pages == [],
       do: "No pages found.",
       else: Enum.map_join(pages, "\n", &"- #{&1.text} (#{&1.type}, id #{&1.id})")
     )}
  end

  defp run("create_page", %{"title" => title} = args, context) when is_binary(title) do
    title = String.trim(title)
    blocks = Map.get(args, "blocks") || []

    cond do
      title == "" ->
        {:error, "Page title is required."}

      not is_list(blocks) ->
        {:error, "blocks must be an array."}

      length(blocks) > @max_blocks_per_call ->
        {:error, "At most #{@max_blocks_per_call} blocks per call."}

      match?(%Backend.Agents.Session{mode: "suggest"}, context.session) ->
        {:error, "This session suggests changes on an existing page; creating new pages isn't allowed."}

      context.access_mode == "owner_read" ->
        {:error, "This agent is read-only and cannot create pages."}

      context.access_mode == "owner_suggest" ->
        {:error, "This agent can only suggest changes on existing pages; use `suggest_page_changes`."}

      true ->
        with :ok <- valid_blocks(blocks, context),
             {:ok, target, submit_ctx} <- resolve_create_page_target(args["parent_page_id"], context) do
          page_id = Ecto.UUID.generate()

          {child_ops, child_ids} =
            build_block_operations(page_id, context.workspace_id, nil, blocks)

          page_ops =
            case target do
              {:parent, parent} ->
                [
                  op("set", page_id, [], %{
                    "id" => page_id,
                    "type" => "page",
                    "workspace_id" => parent.workspace_id,
                    "space_id" => parent.space_id,
                    "alive" => true,
                    "children" => [],
                    "properties" => %{},
                    "textState" => Base.encode64(TextCrdt.put_plain_text(title).text_state)
                  }),
                  op("setParent", page_id, [], %{"parentId" => parent.id}),
                  op("listAfter", parent.id, ["children"], %{"id" => page_id})
                ]

              {:personal_space, space} ->
                [
                  op("set", page_id, [], %{
                    "id" => page_id,
                    "type" => "page",
                    "workspace_id" => context.workspace_id,
                    "space_id" => space.id,
                    "parent_id" => nil,
                    "alive" => true,
                    "children" => [],
                    "properties" => %{},
                    "textState" => Base.encode64(TextCrdt.put_plain_text(title).text_state)
                  }),
                  %{
                    "command" => "sidebarAddPrivatePage",
                    "pointer" => %{"table" => "sidebar", "id" => context.workspace_id},
                    "path" => [],
                    "args" => %{
                      "itemId" => Ecto.UUID.generate(),
                      "pageBlockId" => page_id,
                      "rank" => "a#{System.system_time(:millisecond)}"
                    }
                  }
                ]
            end

          with {:ok, _} <- submit(submit_ctx, context.workspace_id, page_ops ++ child_ops) do
            record_session_change(context, %{
              "action" => "create_page",
              "pageId" => page_id,
              "targetPageId" => page_id,
              "pageTitle" => title,
              "items" =>
                Enum.take(blocks, 8)
                |> Enum.map(fn b ->
                  %{"op" => "add", "type" => b["type"], "text" => truncate_change(b["text"])}
                end),
              "totalCount" => length(child_ids)
            })

            {:ok,
             "Created page \"#{title}\" (id #{page_id}) with #{length(child_ids)} block(s)."}
          end
        end
    end
  end

  defp run("add_blocks", %{"page_id" => page_id, "blocks" => blocks} = args, context)
       when is_list(blocks) do
    cond do
      blocks == [] ->
        {:error, "Provide at least one block."}

      length(blocks) > @max_blocks_per_call ->
        {:error, "At most #{@max_blocks_per_call} blocks per call."}

      true ->
        with {:ok, page} <- viewable_block(context, page_id),
             :ok <- ensure_page_container(page),
             :ok <- writable(context, page),
             {:ok, context} <- editable(context, page),
             :ok <- valid_blocks(blocks, context) do
          after_id = args["after_block_id"]
          after_id = if after_id in page.children, do: after_id

          {operations, ids} =
            build_block_operations(page.id, page.workspace_id, after_id, blocks)

          with {:ok, _} <- submit(context, page.workspace_id, operations) do
            record_session_change(
              context,
              Map.merge(page_change_target(page), %{
                "action" => "add_blocks",
                "items" =>
                  Enum.take(blocks, 8)
                  |> Enum.map(fn b ->
                    %{"op" => "add", "type" => b["type"], "text" => truncate_change(b["text"])}
                  end),
                "totalCount" => length(ids)
              })
            )

            {:ok, "Added #{length(ids)} block(s): #{Enum.join(ids, ", ")}"}
          end
        end
    end
  end

  defp run("update_block", %{"block_id" => block_id, "html" => html}, context)
       when is_binary(html) do
    cond do
      byte_size(html) > @max_html_block_bytes ->
        {:error, "HTML block must be at most #{@max_html_block_bytes} bytes."}

      true ->
        with {:ok, block} <- viewable_block(context, block_id),
             true <- block.type == :html || {:error, "`html` can only be updated on an `html` block."},
             :ok <- writable(context, block),
             {:ok, context} <- editable(context, block) do
          operations = [op("update", block.id, [], %{"properties" => %{"html" => html}})]

          with {:ok, _} <- submit(context, block.workspace_id, operations) do
            record_session_change(
              context,
              Map.merge(page_change_target(block), %{
                "action" => "update_block",
                "items" => [%{"op" => "update", "blockId" => block.id, "type" => "html", "text" => "Updated HTML widget"}],
                "totalCount" => 1
              })
            )

            {:ok, "Updated html block #{block.id}."}
          end
        end
    end
  end

  defp run("update_block", %{"block_id" => block_id, "text" => text} = args, context)
       when is_binary(text) do
    with {:ok, block} <- viewable_block(context, block_id),
         :ok <- ensure_content_block(block),
         :ok <- writable(context, block),
         {:ok, context} <- editable(context, block),
         :ok <-
           if(args["type"] in [nil | @text_types], do: :ok, else: {:error, "Unknown block type"}) do
      before_text = block.text || ""
      state = with %{text_state: state} <- Blocks.stored_text(block.id), do: state
      {:ok, update} = TextCrdt.spans_update(state, [%{"insert" => text}])

      target_type = args["type"] || to_string(block.type)
      type_changed? = target_type != to_string(block.type)
      next_props = block_properties_for_update(block, target_type, args, type_changed?)

      operations =
        [op("textUpdate", block.id, [], %{"update" => Base.encode64(update)})] ++
          if type_changed? or next_props != (block.properties || %{}),
            do: [op("update", block.id, [], %{"type" => target_type, "properties" => next_props})],
            else: []

      with {:ok, _} <- submit(context, block.workspace_id, operations) do
        record_session_change(
          context,
          Map.merge(page_change_target(block), %{
            "action" => "update_block",
            "items" => [
              %{
                "op" => "update",
                "type" => target_type,
                "beforeText" => truncate_change(before_text),
                "afterText" => truncate_change(text)
              }
            ],
            "totalCount" => 1
          })
        )

        {:ok, "Updated block #{block.id}."}
      end
    end
  end

  defp run("delete_block", %{"block_id" => block_id}, context) do
    with {:ok, block} <- viewable_block(context, block_id),
         :ok <- ensure_content_block(block),
         :ok <- writable(context, block),
         {:ok, context} <- editable(context, block),
         {:ok, _} <-
           submit(context, block.workspace_id, [op("update", block.id, [], %{"alive" => false})]) do
      record_session_change(
        context,
        Map.merge(page_change_target(block), %{
          "action" => "delete_block",
          "items" => [
            %{
              "op" => "delete",
              "type" => to_string(block.type),
              "beforeText" => truncate_change(block.text || "")
            }
          ],
          "totalCount" => 1
        })
      )

      {:ok, "Deleted block #{block.id}."}
    end
  end

  defp run("suggest_page_changes", %{"page_id" => page_id, "changes" => changes} = args, context)
       when is_list(changes) do
    cond do
      changes == [] ->
        {:error, "Provide at least one change."}

      length(changes) > @max_blocks_per_call ->
        {:error, "At most #{@max_blocks_per_call} changes per call."}

      context.access_mode == "owner_read" ->
        {:error, "This agent is read-only and cannot suggest changes."}

      true ->
        with {:ok, page} <- viewable_block(context, page_id),
             :ok <- ensure_page_container(page),
             {:ok, submit_ctx} <- suggestable(context, page) do
          summary =
            case args["summary"] |> to_string() |> String.trim() do
              "" -> "Suggested by #{context.user.name}"
              text -> String.slice(text, 0, 120)
            end

          branch = Branches.create!(context.user, page, summary, "agent")
          branch_page = Repo.get!(Block, branch.branch_page_id)
          change_items = preview_suggestion_items(branch, changes)

          case build_suggestion_ops(branch, branch_page, changes) do
            {:ok, ops, applied_count} ->
              with {:ok, _} <- submit(submit_ctx, page.workspace_id, ops) do
                record_session_change(context, %{
                  "action" => "suggest_page_changes",
                  "pageId" => page.id,
                  "pageTitle" => page.text || "Untitled",
                  "branchId" => branch.id,
                  "branchPageId" => branch.branch_page_id,
                  "targetPageId" => branch.branch_page_id,
                  "branchName" => summary,
                  "items" => Enum.take(change_items, 8),
                  "totalCount" => applied_count
                })

                {:ok,
                 Jason.encode!(%{
                   status: "suggested",
                   branchId: branch.id,
                   branchPageId: branch.branch_page_id,
                   pageId: page.id,
                   summary: summary,
                   changesApplied: applied_count,
                   note:
                     "Created a reviewable suggestion branch on \"#{page.text}\". A human can inspect the diff and merge or discard it in Draftet."
                 })}
              end

            {:error, msg} ->
              {:error, msg}
          end
        end
    end
  end

  ## Table tools

  defp run("get_table", %{"table_id" => table_id} = args, context) do
    with {:ok, table} <- viewable_table(context, table_id) do
      {fields, _serialized} = Tables.sync_fields(table.workspace_id, table.id)
      reader = effective_reader(context, table)
      views = list_table_views(table)

      schema = %{
        tableId: table.id,
        name: table.text || "",
        pagesEnabled: Tables.pages_enabled?(table),
        fields:
          Enum.map(fields, fn f ->
            %{
              id: f.id,
              name: f.name,
              type: Atom.to_string(f.type),
              options: Enum.map(f.options || [], & &1.name)
            }
          end),
        views:
          Enum.map(views, fn v ->
            %{
              id: v.id,
              name: v.text || "View",
              viewType: (v.properties || %{})["viewType"] || "grid",
              hasHtml: is_binary((v.properties || %{})["html"]) and (v.properties || %{})["html"] != ""
            }
          end)
      }

      payload =
        if args["include_rows"] == true do
          page = RowQuery.query(table.workspace_id, table, nil, reader, %{"limit" => 20})
          Map.put(schema, :rows, format_query_rows(page.rows, fields))
        else
          schema
        end

      {:ok, Jason.encode!(payload)}
    end
  end

  defp run("create_table", %{"title" => title} = args, context) when is_binary(title) do
    title = String.trim(title)
    field_specs = Map.get(args, "fields") || []
    pages_enabled = Map.get(args, "pages_enabled", true) != false

    cond do
      title == "" ->
        {:error, "Table title is required."}

      not is_list(field_specs) ->
        {:error, "fields must be an array."}

      length(field_specs) > 40 ->
        {:error, "At most 40 initial fields per table."}

      match?(%Backend.Agents.Session{mode: "suggest"}, context.session) ->
        {:error, "This session suggests changes on an existing page; creating new tables isn't allowed."}

      context.access_mode == "owner_read" ->
        {:error, "This agent is read-only and cannot create tables."}

      context.access_mode == "owner_suggest" ->
        {:error, "This agent can only suggest changes on existing pages; cannot create tables."}

      true ->
        with :ok <- valid_field_specs(field_specs),
             {:ok, target, submit_ctx} <- resolve_create_page_target(args["parent_page_id"], context) do
          table_id = Ecto.UUID.generate()
          props = %{"pagesEnabled" => pages_enabled}

          table_ops =
            case target do
              {:parent, parent} ->
                [
                  op("set", table_id, [], %{
                    "id" => table_id,
                    "type" => "table",
                    "workspace_id" => parent.workspace_id,
                    "space_id" => parent.space_id,
                    "alive" => true,
                    "children" => [],
                    "properties" => props,
                    "textState" => Base.encode64(TextCrdt.put_plain_text(title).text_state)
                  }),
                  op("setParent", table_id, [], %{"parentId" => parent.id}),
                  op("listAfter", parent.id, ["children"], %{"id" => table_id})
                ]

              {:personal_space, space} ->
                [
                  op("set", table_id, [], %{
                    "id" => table_id,
                    "type" => "table",
                    "workspace_id" => context.workspace_id,
                    "space_id" => space.id,
                    "parent_id" => nil,
                    "alive" => true,
                    "children" => [],
                    "properties" => props,
                    "textState" => Base.encode64(TextCrdt.put_plain_text(title).text_state)
                  }),
                  %{
                    "command" => "sidebarAddPrivatePage",
                    "pointer" => %{"table" => "sidebar", "id" => context.workspace_id},
                    "path" => [],
                    "args" => %{
                      "itemId" => Ecto.UUID.generate(),
                      "pageBlockId" => table_id,
                      "rank" => "a#{System.system_time(:millisecond)}"
                    }
                  }
                ]
            end

          with {:ok, _} <- submit(submit_ctx, context.workspace_id, table_ops) do
            field_ops = build_initial_field_ops(table_id, field_specs)

            with {:ok, _} <-
                   if(field_ops == [],
                     do: {:ok, :unchanged},
                     else: submit(submit_ctx, context.workspace_id, field_ops)
                   ) do
              {fields, _} = Tables.sync_fields(context.workspace_id, table_id)
              table = Repo.get!(Block, table_id)
              views = list_table_views(table)

              record_session_change(context, %{
                "action" => "create_table",
                "tableId" => table_id,
                "targetPageId" => table_id,
                "tableName" => title
              })

              {:ok,
               Jason.encode!(%{
                 tableId: table_id,
                 name: title,
                 pagesEnabled: pages_enabled,
                 fields:
                   Enum.map(fields, fn f ->
                     %{
                       id: f.id,
                       name: f.name,
                       type: Atom.to_string(f.type),
                       options: Enum.map(f.options || [], & &1.name)
                     }
                   end),
                 views:
                   Enum.map(views, fn v ->
                     %{id: v.id, name: v.text || "View", viewType: (v.properties || %{})["viewType"] || "grid"}
                   end)
               })}
            end
          end
        end
    end
  end

  defp run("create_table_view", %{"table_id" => table_id, "name" => name, "view_type" => view_type} = args, context)
       when is_binary(name) and is_binary(view_type) do
    name = String.trim(name)
    html = args["html"]

    cond do
      name == "" ->
        {:error, "View name is required."}

      view_type not in @table_view_types ->
        {:error, "view_type must be one of: #{Enum.join(@table_view_types, ", ")}."}

      view_type == "html" and not is_binary(html) ->
        {:error, "Provide an `html` string for `view_type: \"html\"`."}

      is_binary(html) and byte_size(html) > @max_html_view_bytes ->
        {:error, "HTML view must be at most #{@max_html_view_bytes} bytes."}

      true ->
        with {:ok, table} <- viewable_table(context, table_id),
             :ok <- ensure_not_suggest_session(context),
             {:ok, submit_ctx} <- editable(context, table) do
          {fields, _} = Tables.sync_fields(table.workspace_id, table.id)

          with {:ok, props} <- build_table_view_props(table.id, view_type, args, fields) do
            view_id = Ecto.UUID.generate()

            ops = [
              op("set", view_id, [], %{
                "id" => view_id,
                "type" => "table_view",
                "workspace_id" => table.workspace_id,
                "space_id" => table.space_id,
                "alive" => true,
                "children" => [],
                "properties" => props,
                "textState" => Base.encode64(TextCrdt.put_plain_text(name).text_state)
              }),
              op("setParent", view_id, [], %{"parentId" => table.id}),
              op("listAfter", table.id, ["children"], %{"id" => view_id})
            ]

            with {:ok, _} <- submit(submit_ctx, table.workspace_id, ops) do
              record_session_change(context, %{
                "action" => "create_table_view",
                "tableId" => table.id,
                "targetPageId" => table.id,
                "tableName" => table.text || "Untitled table",
                "viewId" => view_id,
                "viewName" => name,
                "viewType" => view_type
              })

              {:ok,
               Jason.encode!(%{
                 viewId: view_id,
                 tableId: table.id,
                 name: name,
                 viewType: view_type
               })}
            end
          end
        end
    end
  end

  defp run("update_table_view", %{"table_id" => table_id, "view_id" => view_id} = args, context) do
    html = args["html"]
    view_type = args["view_type"]

    cond do
      not is_nil(view_type) and view_type not in @table_view_types ->
        {:error, "view_type must be one of: #{Enum.join(@table_view_types, ", ")}."}

      is_binary(html) and byte_size(html) > @max_html_view_bytes ->
        {:error, "HTML view must be at most #{@max_html_view_bytes} bytes."}

      true ->
        with {:ok, table} <- viewable_table(context, table_id),
             {:ok, view_uuid} <- cast_uuid(view_id, "Invalid view_id."),
             %Block{alive: true, type: :table_view} = view <-
               Repo.get_by(Block, id: view_uuid, workspace_id: table.workspace_id) ||
                 {:error, "View not found."},
             true <- (view.properties || %{})["tableBlockId"] == table.id || {:error, "View does not belong to table."},
             :ok <- ensure_not_suggest_session(context),
             {:ok, submit_ctx} <- editable(context, table) do
          current_props = view.properties || %{}

          next_props =
            current_props
            |> then(&if(is_binary(view_type), do: Map.put(&1, "viewType", view_type), else: &1))
            |> then(&if(is_binary(html), do: Map.put(&1, "html", html), else: &1))

          name_ops =
            case args["name"] do
              name when is_binary(name) ->
                trimmed = String.trim(name)

                if trimmed != "" do
                  state = with %{text_state: state} <- Blocks.stored_text(view.id), do: state
                  {:ok, update} = TextCrdt.spans_update(state, [%{"insert" => trimmed}])
                  [op("textUpdate", view.id, [], %{"update" => Base.encode64(update)})]
                else
                  []
                end

              _ ->
                []
            end

          prop_ops =
            if next_props != current_props,
              do: [op("update", view.id, [], %{"properties" => next_props})],
              else: []

          ops = name_ops ++ prop_ops

          if ops == [] do
            {:ok, "No changes applied to view #{view.id}."}
          else
            with {:ok, _} <- submit(submit_ctx, table.workspace_id, ops) do
              record_session_change(context, %{
                "action" => "update_table_view",
                "tableId" => table.id,
                "targetPageId" => table.id,
                "tableName" => table.text || "Untitled table",
                "viewId" => view.id,
                "viewName" => (is_binary(args["name"]) && String.trim(args["name"]) != "" && String.trim(args["name"])) || view.text || "View",
                "viewType" => next_props["viewType"] || "grid"
              })

              {:ok,
               Jason.encode!(%{
                 viewId: view.id,
                 tableId: table.id,
                 name: (is_binary(args["name"]) && String.trim(args["name"]) != "" && String.trim(args["name"])) || view.text || "View",
                 viewType: next_props["viewType"] || "grid"
               })}
            end
          end
        end
    end
  end

  defp run("query_table", %{"table_id" => table_id} = args, context) do
    with {:ok, table} <- viewable_table(context, table_id) do
      {fields, _serialized} = Tables.sync_fields(table.workspace_id, table.id)
      reader = effective_reader(context, table)
      limit = clamp_limit(args["limit"], 25, 100)

      with {:ok, query_params} <- build_row_query_params(args, fields, limit) do
        result = RowQuery.query(table.workspace_id, table, nil, reader, query_params)

        {:ok,
         Jason.encode!(%{
           tableId: table.id,
           name: table.text || "",
           rows: format_query_rows(result.rows, fields),
           hasMore: result.page.hasMore,
           nextCursor: result.page.nextCursor
         })}
      end
    end
  end

  defp run("create_table_row", %{"table_id" => table_id} = args, context) do
    values = if is_map(args["values"]), do: args["values"], else: %{}

    with {:ok, table} <- viewable_table(context, table_id),
         :ok <- ensure_not_suggest_session(context),
         {:ok, submit_ctx} <- editable(context, table) do
      {fields, _serialized} = Tables.sync_fields(table.workspace_id, table.id)
      values = maybe_merge_title(values, args["title"], fields)
      row_id = Ecto.UUID.generate()

      with {:ok, cell_ops} <- build_table_cell_ops(table, row_id, fields, values) do
        create_op = %{
          "command" => "createTableRow",
          "pointer" => %{"table" => "table_row", "id" => row_id},
          "path" => [],
          "args" => %{"tableId" => table.id}
        }

        with {:ok, _} <- submit(submit_ctx, table.workspace_id, [create_op | cell_ops]) do
          record_session_change(context, %{
            "action" => "create_table_row",
            "tableId" => table.id,
            "targetPageId" => table.id,
            "tableName" => table.text || "Untitled table",
            "rowId" => row_id,
            "rowTitle" => row_title_from_values(values, fields),
            "fields" => preview_table_values(values, fields, nil)
          })

          {:ok, Jason.encode!(%{rowId: row_id, tableId: table.id})}
        end
      end
    end
  end

  defp run(
         "update_table_row",
         %{"table_id" => table_id, "row_id" => row_id, "values" => values},
         context
       )
       when is_binary(row_id) and is_map(values) do
    with {:ok, table} <- viewable_table(context, table_id),
         {:ok, row_uuid} <- cast_uuid(row_id, "Invalid row_id."),
         %Row{alive: true} = existing_row <-
           Repo.get_by(Row, id: row_uuid, table_id: table.id, workspace_id: table.workspace_id) ||
             {:error, "Row not found in table."},
         :ok <- ensure_not_suggest_session(context),
         {:ok, submit_ctx} <- editable(context, table) do
      {fields, _serialized} = Tables.sync_fields(table.workspace_id, table.id)

      with {:ok, cell_ops} <- build_table_cell_ops(table, row_uuid, fields, values) do
        if cell_ops == [] do
          {:ok, "No fields changed."}
        else
          with {:ok, _} <- submit(submit_ctx, table.workspace_id, cell_ops) do
            record_session_change(context, %{
              "action" => "update_table_row",
              "tableId" => table.id,
              "targetPageId" => table.id,
              "tableName" => table.text || "Untitled table",
              "rowId" => row_uuid,
              "rowTitle" =>
                row_title_from_values(values, fields) || existing_row.title || "Untitled row",
              "fields" => preview_table_values(values, fields, existing_row)
            })

            {:ok, Jason.encode!(%{rowId: row_uuid, tableId: table.id, updated: length(cell_ops)})}
          end
        end
      end
    end
  end

  defp run("delete_table_row", %{"table_id" => table_id, "row_id" => row_id}, context)
       when is_binary(row_id) do
    with {:ok, table} <- viewable_table(context, table_id),
         {:ok, row_uuid} <- cast_uuid(row_id, "Invalid row_id."),
         %Row{alive: true} = existing_row <-
           Repo.get_by(Row, id: row_uuid, table_id: table.id, workspace_id: table.workspace_id) ||
             {:error, "Row not found in table."},
         :ok <- ensure_not_suggest_session(context),
         {:ok, submit_ctx} <- editable(context, table) do
      delete_op = %{
        "command" => "deleteTableRow",
        "pointer" => %{"table" => "table_row", "id" => row_uuid},
        "path" => [],
        "args" => %{"tableId" => table.id}
      }

      with {:ok, _} <- submit(submit_ctx, table.workspace_id, [delete_op]) do
        record_session_change(context, %{
          "action" => "delete_table_row",
          "tableId" => table.id,
          "targetPageId" => table.id,
          "tableName" => table.text || "Untitled table",
          "rowId" => row_uuid,
          "rowTitle" => existing_row.title || "Untitled row"
        })

        {:ok, "Deleted row #{row_uuid}."}
      end
    end
  end

  ## App tools

  defp run("list_app_functions", %{"app_id" => app_id}, context) do
    with {:ok, app_block} <- viewable_app(context, app_id) do
      {_block, app_user} = Apps.get_app_with_user!(app_block.workspace_id, app_block.id)
      reader = effective_reader(context, app_block)
      snapshot = Apps.schema_snapshot(app_block, app_user, actor: reader, filter_bound_by_actor: true)

      callable_fns =
        Enum.filter(snapshot.functions, fn f -> f.visibility in ["public", "app"] end)

      {:ok,
       Jason.encode!(%{
         appId: app_block.id,
         name: app_block.text || "",
         functions: callable_fns,
         tables: Enum.map(snapshot.tables, &%{alias: &1.alias, name: &1.name, tableId: &1.tableId})
       })}
    end
  end

  defp run(
         "call_app_function",
         %{"app_id" => app_id, "name" => fn_name, "kind" => kind} = args,
         context
       )
       when is_binary(fn_name) and kind in ["query", "mutation", "action"] do
    fn_args = Map.get(args, "args") || %{}
    mutating? = kind in ["mutation", "action"]

    cond do
      not is_map(fn_args) ->
        {:error, "args must be a JSON object."}

      mutating? and context.access_mode == "owner_read" ->
        {:error, "This agent is read-only and cannot run app mutations or actions."}

      mutating? and context.access_mode == "owner_suggest" ->
        {:error, "This agent is limited to suggesting page changes and cannot run app mutations or actions."}

      mutating? and match?(%Backend.Agents.Session{mode: "suggest"}, context.session) ->
        {:error, "App mutations and actions cannot be called in a suggest-only session."}

      true ->
        with {:ok, app_block} <- viewable_app(context, app_id) do
          caller = effective_reader(context, app_block)

          res =
            case kind do
              "query" ->
                Functions.query(caller, app_block.id, fn_name, fn_args, visibility_scope: :app_ui)

              "mutation" ->
                Functions.mutate(caller, app_block.id, fn_name, fn_args, nil,
                  visibility_scope: :app_ui
                )

              "action" ->
                Functions.action(caller, app_block.id, fn_name, fn_args,
                  visibility_scope: :app_ui
                )
            end

          case res do
            {:ok, result, _read} -> {:ok, Jason.encode!(%{status: "ok", result: result})}
            {:ok, result} -> {:ok, Jason.encode!(%{status: "ok", result: result})}
            :forbidden -> {:error, "Not allowed to call function #{fn_name} (internal functions cannot be called via MCP)."}
            {:error, msg} -> {:error, to_string(msg)}
          end
        end
    end
  end

  ## Session-only tools

  defp run("show_html", %{"title" => title, "html" => html} = args, context) do
    case context.session do
      %Backend.Agents.Session{} = session ->
        case Backend.Agents.show_html(session, title, html, args["height"]) do
          {:ok, _} ->
            {:ok,
             "Shown in the session. Don't describe the page; reply only with what it doesn't say."}

          {:error, reason} when is_binary(reason) ->
            {:error, reason}

          {:error, _} ->
            {:error, "The page couldn't be stored."}
        end

      _ ->
        {:error, "Pages can only be shown in a session: send N-Session-Id."}
    end
  end

  defp run(
         "request_page",
         %{"page_id" => page_id},
         %{session: %{} = session, for: %{} = person} = context
       ) do
    with {:ok, id} <- Ecto.UUID.cast(page_id),
         %Block{alive: true, type: type} = page when type in [:page, :table, :app] <-
           Repo.get_by(Block, id: id, workspace_id: context.workspace_id),
         true <- Authz.can?(person, :view, page) do
      if reachable?(context, page, :view) do
        {:ok, "You can already read this #{type}."}
      else
        {:ok, _} = Backend.Agents.request_access(session, person, page)

        {:ok,
         "Asked #{person.name} to let you read the #{type}. Their answer comes as a message; if you can't go on without it, end your turn."}
      end
    else
      _ -> {:error, "No such page/table/app, or #{person.name} can't see it."}
    end
  end

  defp run("request_page", %{"page_id" => _}, _context),
    do: {:error, "Only in a session someone wrote in: send N-Session-Id."}

  defp run(name, _args, _context), do: {:error, "Unknown tool or missing arguments: #{name}"}

  ## Helpers

  defp build_block_operations(page_id, workspace_id, after_id, blocks) do
    {operations, ids, _} =
      Enum.reduce(blocks, {[], [], after_id}, fn block, {operations, ids, previous} ->
        id = Ecto.UUID.generate()
        props = initial_block_properties(block["type"], block)
        text = if is_binary(block["text"]), do: block["text"], else: ""

        new = [
          op("set", id, [], %{
            "id" => id,
            "type" => block["type"],
            "workspace_id" => workspace_id,
            "alive" => true,
            "children" => [],
            "properties" => props,
            "textState" => Base.encode64(TextCrdt.put_plain_text(text).text_state)
          }),
          op("setParent", id, [], %{"parentId" => page_id}),
          op("listAfter", page_id, ["children"], %{"id" => id, "afterId" => previous})
        ]

        {operations ++ new, ids ++ [id], id}
      end)

    {operations, ids}
  end

  defp initial_block_properties("todo", block),
    do: if(is_boolean(block["checked"]), do: %{"checked" => block["checked"]}, else: %{})

  defp initial_block_properties("code", block),
    do: if(is_binary(block["language"]), do: %{"language" => block["language"]}, else: %{})

  defp initial_block_properties("html", block),
    do: %{"html" => block["html"] || ""}

  defp initial_block_properties("app_embed", block) do
    entry =
      case block["entry"] do
        e when is_binary(e) and e != "" -> e
        _ -> "main"
      end

    props = if is_map(block["props"]), do: block["props"], else: %{}
    %{"appId" => block["app_id"], "entry" => entry, "props" => props}
  end

  defp initial_block_properties("database_view", block),
    do: %{"viewId" => block["view_id"]}

  defp initial_block_properties(_type, _block), do: %{}

  defp block_properties_for_update(block, target_type, args, type_changed?) do
    base = if type_changed?, do: %{}, else: block.properties || %{}

    case {target_type, args["checked"], args["language"]} do
      {"todo", checked, _} when is_boolean(checked) -> Map.put(base, "checked", checked)
      {"code", _, lang} when is_binary(lang) -> Map.put(base, "language", lang)
      _ -> base
    end
  end

  defp build_suggestion_ops(branch, branch_page, changes) do
    Enum.reduce_while(changes, {:ok, [], 0}, fn change, {:ok, ops_acc, count} ->
      case change["op"] do
        "add" ->
          type = change["type"] || "text"
          text = change["text"]

          if type in @text_types and is_binary(text) do
            after_orig = change["after_block_id"]
            after_copy = after_orig && branch.block_ids[after_orig]
            after_id = if after_copy in branch_page.children, do: after_copy, else: nil
            {new_ops, _} = build_block_operations(branch_page.id, branch_page.workspace_id, after_id, [Map.put(change, "type", type)])
            {:cont, {:ok, ops_acc ++ new_ops, count + 1}}
          else
            {:halt, {:error, "Each add change needs a valid type (#{Enum.join(@text_types, ", ")}) and text."}}
          end

        "update" ->
          orig_id = change["block_id"]
          copy_id = is_binary(orig_id) && branch.block_ids[orig_id]
          text = change["text"]

          with true <- is_binary(copy_id) || {:error, "Unknown block_id #{inspect(orig_id)} on page."},
               true <- is_binary(text) || {:error, "update change requires text."},
               %Block{} = copy_block <- Repo.get(Block, copy_id) || {:error, "Block not found on branch."},
               :ok <- ensure_content_block(copy_block) do
            state = with %{text_state: s} <- Blocks.stored_text(copy_block.id), do: s
            {:ok, update} = TextCrdt.spans_update(state, [%{"insert" => text}])
            target_type = change["type"] || to_string(copy_block.type)

            if target_type not in @text_types do
              {:halt, {:error, "Unknown block type #{inspect(target_type)}."}}
            else
              type_changed? = target_type != to_string(copy_block.type)
              next_props = block_properties_for_update(copy_block, target_type, change, type_changed?)

              new_ops =
                [op("textUpdate", copy_block.id, [], %{"update" => Base.encode64(update)})] ++
                  if(type_changed? or next_props != (copy_block.properties || %{}),
                    do: [op("update", copy_block.id, [], %{"type" => target_type, "properties" => next_props})],
                    else: []
                  )

              {:cont, {:ok, ops_acc ++ new_ops, count + 1}}
            end
          else
            {:error, msg} -> {:halt, {:error, msg}}
          end

        "delete" ->
          orig_id = change["block_id"]
          copy_id = is_binary(orig_id) && branch.block_ids[orig_id]

          with true <- is_binary(copy_id) || {:error, "Unknown block_id #{inspect(orig_id)} on page."},
               %Block{} = copy_block <- Repo.get(Block, copy_id) || {:error, "Block not found on branch."},
               :ok <- ensure_content_block(copy_block) do
            {:cont, {:ok, ops_acc ++ [op("update", copy_block.id, [], %{"alive" => false})], count + 1}}
          else
            {:error, msg} -> {:halt, {:error, msg}}
          end

        other ->
          {:halt, {:error, "Unknown change op #{inspect(other)}; use add, update, or delete."}}
      end
    end)
  end

  defp build_row_query_params(args, fields, limit) do
    by_name = Map.new(fields, &{String.downcase(&1.name), &1})

    with {:ok, filter_map} <- translate_filters(args["filters"], by_name),
         {:ok, sort_list} <- translate_sort(args["sort_field"], args["sort_direction"], by_name) do
      params =
        %{"limit" => limit}
        |> then(&if(is_binary(args["cursor"]) and args["cursor"] != "", do: Map.put(&1, "cursor", args["cursor"]), else: &1))
        |> then(&if(is_binary(args["search"]) and String.trim(args["search"]) != "", do: Map.put(&1, "search", args["search"]), else: &1))
        |> then(&if(filter_map != %{}, do: Map.put(&1, "filter", filter_map), else: &1))
        |> then(&if(sort_list != [], do: Map.put(&1, "sort", sort_list), else: &1))

      {:ok, params}
    end
  end

  defp translate_filters(nil, _by_name), do: {:ok, %{}}
  defp translate_filters([], _by_name), do: {:ok, %{}}

  defp translate_filters(filters, by_name) when is_list(filters) do
    Enum.reduce_while(filters, {:ok, []}, fn item, {:ok, acc} ->
      field_name = item["field"]
      op_name = item["op"]

      case is_binary(field_name) && Map.get(by_name, String.downcase(field_name)) do
        %Field{} = field ->
          case encode_filter_value(field, op_name, item["value"]) do
            {:ok, encoded} ->
              cond_map =
                %{"fieldId" => field.id, "op" => op_name}
                |> then(&if(encoded == :omit, do: &1, else: Map.put(&1, "value", encoded)))

              {:cont, {:ok, [cond_map | acc]}}

            {:error, msg} ->
              {:halt, {:error, msg}}
          end

        _ ->
          {:halt, {:error, "Unknown field #{inspect(field_name)} in filters."}}
      end
    end)
    |> case do
      {:ok, conditions} -> {:ok, %{"op" => "and", "conditions" => Enum.reverse(conditions)}}
      error -> error
    end
  end

  defp translate_filters(_, _), do: {:error, "filters must be an array."}

  defp encode_filter_value(_field, op_name, _val) when op_name in ["is_empty", "is_not_empty"],
    do: {:ok, :omit}

  defp encode_filter_value(%Field{type: type} = field, _op_name, val)
       when type in [:select, :status] and is_binary(val) do
    case resolve_option_id(field, val) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "Unknown option #{inspect(val)} for field #{inspect(field.name)}."}
    end
  end

  defp encode_filter_value(%Field{type: :multi_select} = field, _op_name, val) when is_binary(val) do
    case resolve_option_id(field, val) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "Unknown option #{inspect(val)} for field #{inspect(field.name)}."}
    end
  end

  defp encode_filter_value(_field, _op_name, val), do: {:ok, val}

  defp translate_sort(nil, _dir, _by_name), do: {:ok, []}
  defp translate_sort("", _dir, _by_name), do: {:ok, []}

  defp translate_sort(field_name, dir, by_name) when is_binary(field_name) do
    case Map.get(by_name, String.downcase(field_name)) do
      %Field{} = field ->
        direction = if dir == "desc", do: "desc", else: "asc"
        {:ok, [%{"fieldId" => field.id, "direction" => direction}]}

      nil ->
        {:error, "Unknown sort_field #{inspect(field_name)}."}
    end
  end

  defp format_query_rows(rows, fields) do
    Enum.map(rows, fn %Row{} = row ->
      cells = row.cell_values || %{}
      row_title = row.title || ""

      Enum.reduce(fields, %{"_id" => row.id}, fn field, acc ->
        raw = Map.get(cells, field.id)

        val =
          case field.type do
            :title ->
              if is_binary(raw) and raw != "", do: raw, else: row_title

            :created_time ->
              row.created_at

            :last_edited_time ->
              row.updated_at

            :unique_id ->
              row.number

            type when type in [:select, :status] ->
              option_name_for(field, raw)

            :multi_select when is_list(raw) ->
              Enum.map(raw, &option_name_for(field, &1))

            :boolean ->
              raw == true

            _ ->
              raw
          end

        Map.put(acc, field.name, val)
      end)
    end)
  end

  defp option_name_for(_field, nil), do: nil

  defp option_name_for(%Field{options: options}, id) do
    case Enum.find(options || [], &(&1.id == id)) do
      %{name: name} -> name
      nil -> id
    end
  end

  defp build_table_cell_ops(table, row_id, fields, values) do
    by_name = Map.new(fields, &{String.downcase(&1.name), &1})
    by_id = Map.new(fields, &{&1.id, &1})

    Enum.reduce_while(values, {:ok, []}, fn {key, raw_val}, {:ok, acc} ->
      field = Map.get(by_name, String.downcase(to_string(key))) || Map.get(by_id, to_string(key))

      cond do
        is_nil(field) ->
          {:halt, {:error, "Unknown field #{inspect(key)} on table #{inspect(table.text)}."}}

        field.type in [:created_time, :created_by, :last_edited_time, :unique_id, :rollup] ->
          {:halt, {:error, "Field #{inspect(field.name)} is read-only."}}

        true ->
          case encode_cell_value(field, raw_val) do
            {:ok, encoded} ->
              op = %{
                "command" => "setTableCell",
                "pointer" => %{"table" => "table_cell", "id" => "#{row_id}:#{field.id}"},
                "path" => [],
                "args" => %{
                  "tableId" => table.id,
                  "rowId" => row_id,
                  "fieldId" => field.id,
                  "value" => encoded
                }
              }

              {:cont, {:ok, [op | acc]}}

            {:error, msg} ->
              {:halt, {:error, msg}}
          end
      end
    end)
    |> case do
      {:ok, ops} -> {:ok, Enum.reverse(ops)}
      error -> error
    end
  end

  defp encode_cell_value(_field, nil), do: {:ok, nil}

  defp encode_cell_value(%Field{type: type} = field, val) when type in [:select, :status] do
    if is_binary(val) do
      case resolve_option_id(field, val) do
        {:ok, id} -> {:ok, id}
        :error -> {:error, "Unknown option #{inspect(val)} for field #{inspect(field.name)}."}
      end
    else
      {:error, "Field #{inspect(field.name)} expects an option name string."}
    end
  end

  defp encode_cell_value(%Field{type: :multi_select} = field, vals) when is_list(vals) do
    Enum.reduce_while(vals, {:ok, []}, fn v, {:ok, acc} ->
      case is_binary(v) && resolve_option_id(field, v) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        _ -> {:halt, {:error, "Unknown option #{inspect(v)} for field #{inspect(field.name)}."}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  defp encode_cell_value(%Field{type: :datetime} = field, val) when is_binary(val) do
    case CellValue.normalize(:datetime, val, field.config) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, msg} -> {:error, "#{field.name}: #{msg}"}
    end
  end

  defp encode_cell_value(%Field{type: :number}, val) when is_number(val),
    do: {:ok, to_string(val)}

  defp encode_cell_value(_field, val), do: {:ok, val}

  defp maybe_merge_title(values, title, fields) when is_binary(title) and title != "" do
    case Enum.find(fields, &(&1.type == :title)) do
      %Field{name: name, id: id} ->
        if Map.has_key?(values, name) or Map.has_key?(values, id) or
             Enum.any?(Map.keys(values), &(String.downcase(to_string(&1)) == String.downcase(name))) do
          values
        else
          Map.put(values, name, title)
        end

      nil ->
        values
    end
  end

  defp maybe_merge_title(values, _title, _fields), do: values

  defp resolve_option_id(%Field{options: options}, name_or_id) do
    lower = String.downcase(String.trim(name_or_id))

    case Enum.find(options || [], fn o ->
           o.id == name_or_id or String.downcase(o.name) == lower
         end) do
      %{id: id} -> {:ok, id}
      nil -> :error
    end
  end

  defp clamp_limit(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp_limit(_n, default, _max), do: default

  defp cast_uuid(id, err_msg) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, err_msg}
    end
  end

  defp outline(ids, by_id, depth) do
    Enum.flat_map(ids, fn id ->
      case by_id[id] do
        nil ->
          []

        %Block{type: type} = block
        when type in [:page, :table, :table_view, :conversation, :agent, :app] ->
          [indent(depth) <> "- [#{block.id}] (#{type}) #{block.text}"]

        block ->
          text = if block.type == :divider, do: "---", else: Backend.Agents.block_prompt(block)

          [
            indent(depth) <> "- [#{block.id}] (#{block.type}) #{text}"
            | outline(block.children, by_id, depth + 1)
          ]
      end
    end)
  end

  defp indent(depth), do: String.duplicate("  ", depth)

  defp filter_block_types("page"), do: [:page]
  defp filter_block_types("table"), do: [:table]
  defp filter_block_types("app"), do: [:app]
  defp filter_block_types(_), do: [:page, :table, :app]

  defp list_table_views(%Block{id: table_id, workspace_id: workspace_id, children: children}) do
    views =
      Repo.all(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.parent_id == ^table_id and
              b.type == :table_view and b.alive == true
      )

    order = children |> Enum.with_index() |> Map.new()
    Enum.sort_by(views, &Map.get(order, &1.id, 999_999))
  end

  defp valid_field_specs(specs) do
    Enum.reduce_while(specs, :ok, fn spec, :ok ->
      name = is_map(spec) && spec["name"]
      type = is_map(spec) && spec["type"]
      options = is_map(spec) && spec["options"]

      cond do
        not is_binary(name) or String.trim(name) == "" ->
          {:halt, {:error, "Each field needs a non-empty `name`."}}

        type not in @creatable_field_types ->
          {:halt, {:error, "Unsupported field type #{inspect(type)}; use: #{Enum.join(@creatable_field_types, ", ")}."}}

        not is_nil(options) and not (is_list(options) and Enum.all?(options, &is_binary/1)) ->
          {:halt, {:error, "Field `options` must be an array of strings."}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp build_initial_field_ops(table_id, specs) do
    specs
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {spec, idx} ->
      field_id = Ecto.UUID.generate()
      rank = "b" <> String.pad_leading(Integer.to_string(idx), 4, "0")
      type = spec["type"]

      create_field_op = %{
        "command" => "createTableField",
        "pointer" => %{"table" => "table_field", "id" => field_id},
        "path" => [],
        "args" => %{
          "tableId" => table_id,
          "type" => type,
          "name" => String.trim(spec["name"]),
          "rank" => rank,
          "config" => %{}
        }
      }

      option_ops =
        if type in ["select", "status", "multi_select"] and is_list(spec["options"]) do
          default_status_names = MapSet.new(["not started", "in progress", "done"])

          spec["options"]
          |> Enum.map(&String.trim/1)
          |> Enum.reject(fn name ->
            name == "" or (type == "status" and MapSet.member?(default_status_names, String.downcase(name)))
          end)
          |> Enum.uniq_by(&String.downcase/1)
          |> Enum.with_index(1)
          |> Enum.map(fn {opt_name, opt_idx} ->
            base_args = %{
              "tableId" => table_id,
              "fieldId" => field_id,
              "name" => opt_name,
              "rank" => "z" <> String.pad_leading(Integer.to_string(opt_idx), 4, "0")
            }

            args = if type == "status", do: Map.put(base_args, "group", "to_do"), else: base_args

            %{
              "command" => "createTableFieldOption",
              "pointer" => %{"table" => "table_field_option", "id" => Ecto.UUID.generate()},
              "path" => [],
              "args" => args
            }
          end)
        else
          []
        end

      [create_field_op | option_ops]
    end)
  end

  defp build_table_view_props(table_id, view_type, args, fields) do
    by_name = Map.new(fields, &{String.downcase(&1.name), &1})

    base =
      %{"tableBlockId" => table_id, "viewType" => view_type}
      |> then(&if(is_binary(args["html"]), do: Map.put(&1, "html", args["html"]), else: &1))
      |> then(
        &if(args["card_size"] in ["small", "medium", "large"],
          do: Map.put(&1, "cardSize", args["card_size"]),
          else: &1
        )
      )

    with {:ok, base} <- put_optional_field_id(base, "groupByFieldId", args["group_by_field"], by_name),
         {:ok, base} <- put_optional_field_id(base, "dateFieldId", args["date_field"], by_name),
         {:ok, base} <- put_optional_field_id(base, "endDateFieldId", args["end_date_field"], by_name) do
      {:ok, base}
    end
  end

  defp put_optional_field_id(props, _key, nil, _by_name), do: {:ok, props}
  defp put_optional_field_id(props, _key, "", _by_name), do: {:ok, props}

  defp put_optional_field_id(props, key, field_name, by_name) when is_binary(field_name) do
    case Map.get(by_name, String.downcase(String.trim(field_name))) do
      %Field{id: id} -> {:ok, Map.put(props, key, id)}
      nil -> {:error, "Unknown field #{inspect(field_name)} on table."}
    end
  end

  defp put_optional_field_id(_props, key, _other, _by_name),
    do: {:error, "#{key} must be a field name string."}

  defp valid_blocks(blocks, context) do
    Enum.reduce_while(blocks, :ok, fn block, :ok ->
      case valid_block(block, context) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp valid_block(%{"type" => type, "text" => text}, _context)
       when type in @text_types and is_binary(text),
       do: :ok

  defp valid_block(%{"type" => "html", "html" => html}, _context) when is_binary(html) do
    if byte_size(html) <= @max_html_block_bytes,
      do: :ok,
      else: {:error, "HTML block must be at most #{@max_html_block_bytes} bytes."}
  end

  defp valid_block(%{"type" => "html"}, _context),
    do: {:error, "An `html` block requires an `html` string."}

  defp valid_block(%{"type" => "app_embed", "app_id" => app_id} = block, context)
       when is_binary(app_id) do
    entry = Map.get(block, "entry", "main")
    props = Map.get(block, "props", %{})

    cond do
      not is_binary(entry) or not Regex.match?(~r/^[a-zA-Z0-9_-]{1,64}$/, entry) ->
        {:error, "Invalid `entry` name for `app_embed`."}

      not is_map(props) ->
        {:error, "`props` for `app_embed` must be an object."}

      true ->
        case viewable_app(context, app_id) do
          {:ok, _app} -> :ok
          error -> error
        end
    end
  end

  defp valid_block(%{"type" => "app_embed"}, _context),
    do: {:error, "An `app_embed` block requires `app_id`."}

  defp valid_block(%{"type" => "database_view", "view_id" => view_id}, context)
       when is_binary(view_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(view_id),
         %Block{alive: true, type: :table_view} = view <-
           Repo.get_by(Block, id: uuid, workspace_id: context.workspace_id),
         true <- reachable?(context, view, :view) do
      :ok
    else
      _ -> {:error, "No such table view #{inspect(view_id)}, or #{who(context)} can't see it."}
    end
  end

  defp valid_block(%{"type" => "database_view"}, _context),
    do: {:error, "A `database_view` block requires `view_id`."}

  defp valid_block(_other, _context) do
    {:error,
     "Each block needs a valid `type` (#{Enum.join(@addable_block_types, ", ")}) and required fields (`text` for text blocks, `html` for html, `app_id` for app_embed, `view_id` for database_view)."}
  end

  defp ensure_page_container(%Block{type: :page}), do: :ok

  defp ensure_page_container(%Block{type: type}),
    do: {:error, "Target block is a #{type}, not a page."}

  defp ensure_content_block(%Block{type: type}) when type in @protected_block_types,
    do: {:error, "Cannot directly modify or delete a #{type} block with this tool."}

  defp ensure_content_block(%Block{}), do: :ok

  defp ensure_not_suggest_session(%{session: %Backend.Agents.Session{mode: "suggest"}}),
    do: {:error, "Table writes aren't allowed in a suggest-only page session."}

  defp ensure_not_suggest_session(_context), do: :ok

  defp viewable_block(context, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Block{alive: true} = block <-
           Repo.get_by(Block, id: id, workspace_id: context.workspace_id),
         true <- reachable?(context, block, :view) do
      {:ok, block}
    else
      _ ->
        {:error,
         "No such block, or #{who(context)} can't see it." <>
           if(context.for, do: " If #{context.for.name} can, ask with `request_page`.", else: "")}
    end
  end

  defp viewable_table(context, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Block{alive: true, type: :table} = table <-
           Repo.get_by(Block, id: id, workspace_id: context.workspace_id),
         true <- reachable?(context, table, :view) do
      {:ok, table}
    else
      _ ->
        {:error,
         "No such table, or #{who(context)} can't see it." <>
           if(context.for, do: " If #{context.for.name} can, ask with `request_page`.", else: "")}
    end
  end

  defp viewable_app(context, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Block{alive: true, type: :app} = app <-
           Repo.get_by(Block, id: id, workspace_id: context.workspace_id),
         true <- reachable?(context, app, :view) do
      {:ok, app}
    else
      _ -> {:error, "No such app, or #{who(context)} can't see it."}
    end
  end

  defp resolve_create_page_target(parent_id, context) when is_binary(parent_id) and parent_id != "" do
    with {:ok, parent} <- viewable_block(context, parent_id),
         :ok <- ensure_page_container(parent),
         {:ok, submit_ctx} <- editable(context, parent) do
      {:ok, {:parent, parent}, submit_ctx}
    end
  end

  defp resolve_create_page_target(_nil_or_empty, %{access_mode: "owner_edit", owner: %{} = owner} = context) do
    if context.for != nil and context.for.id != owner.id do
      {:error, "Provide parent_page_id when creating a page in a shared session."}
    else
      workspace = Workspaces.get_workspace!(context.workspace_id)
      space = Permissions.ensure_personal_space!(workspace, owner.id)
      {:ok, {:personal_space, space}, Map.put(context, :authorized_by, owner)}
    end
  end

  defp resolve_create_page_target(_, _context) do
    {:error, "Provide parent_page_id (the parent page to create the new page inside)."}
  end

  defp effective_reader(context, block) do
    cond do
      context.owner != nil and Authz.can?(context.owner, :view, block) and
          (context.for == nil or Authz.can?(context.for, :view, block)) ->
        context.owner

      context.for != nil and not Authz.can?(context.user, :view, block) ->
        context.for

      true ->
        context.user
    end
  end

  # What the agent reaches: its own access, its active owner's access (for personal owner_* modes),
  # and what the session grants — never more than the session's person (`turn_prompter`) may.
  defp reachable?(context, block, capability) do
    owner_allows? =
      case {context.access_mode, context.owner, capability} do
        {"owner_read", %{} = owner, :view} -> Authz.can?(owner, :view, block)
        {"owner_suggest", %{} = owner, :view} -> Authz.can?(owner, :view, block)
        {"owner_edit", %{} = owner, cap} -> Authz.can?(owner, cap, block)
        _ -> false
      end

    agent_allows? =
      Authz.can?(context.user, capability, block) or
        Backend.Agents.granted?(context.session, block, capability) or
        owner_allows?

    agent_allows? and (context.for == nil or Authz.can?(context.for, capability, block))
  end

  defp reachable_pages(pages, context) do
    granted = context.session |> Backend.Agents.granted_pages() |> MapSet.new(& &1.id)
    own = pages |> Authz.filter_viewable_blocks(context.user) |> MapSet.new(& &1.id)

    owner_ids =
      if context.owner do
        pages |> Authz.filter_viewable_blocks(context.owner) |> MapSet.new(& &1.id)
      else
        MapSet.new()
      end

    Enum.filter(
      pages,
      &(MapSet.member?(own, &1.id) or MapSet.member?(owner_ids, &1.id) or
          MapSet.member?(granted, &1.id))
    )
  end

  defp for_person(blocks, %{for: nil}), do: blocks
  defp for_person(blocks, context), do: Authz.filter_viewable_blocks(blocks, context.for)

  # Direct edit check: enforces `owner_read` and `owner_suggest` hard ceilings, plus
  # `authorized_by` delegation when using owner-inherited or session-granted write access.
  defp editable(%{access_mode: "owner_read"}, _block),
    do: {:error, "This agent is read-only and cannot modify workspace content."}

  defp editable(%{access_mode: "owner_suggest", session: %Backend.Agents.Session{mode: "suggest"}} = context, block) do
    # Inside an active `suggest` session, `writable/2` already restricts edits to the branch copy!
    editable_with_owner_or_grant(context, block)
  end

  defp editable(%{access_mode: "owner_suggest"}, _block),
    do: {:error, "This agent can only suggest changes; use `suggest_page_changes` instead of direct edits."}

  defp editable(context, block), do: editable_with_owner_or_grant(context, block)

  defp editable_with_owner_or_grant(context, block) do
    cond do
      context.for != nil and not Authz.can?(context.for, :edit_content, block) ->
        {:error, "#{who(context)} isn't allowed to change this."}

      Authz.can?(context.user, :edit_content, block) ->
        {:ok, context}

      context.owner != nil and context.access_mode in ["owner_edit", "owner_suggest"] and
          Authz.can?(context.owner, :edit_content, block) ->
        {:ok, Map.put(context, :authorized_by, context.owner)}

      Backend.Agents.granted?(context.session, block, :edit_content) and context.for != nil ->
        {:ok, Map.put(context, :authorized_by, context.for)}

      true ->
        {:error, "#{who(context)} isn't allowed to change this."}
    end
  end

  defp suggestable(%{access_mode: "owner_read"}, _page),
    do: {:error, "This agent is read-only and cannot suggest changes."}

  defp suggestable(context, page) do
    cond do
      context.for != nil and not Authz.can?(context.for, :edit_content, page) ->
        {:error, "#{who(context)} isn't allowed to suggest changes on this page."}

      Authz.can?(context.user, :edit_content, page) ->
        {:ok, context}

      context.owner != nil and context.access_mode in ["owner_edit", "owner_suggest"] and
          Authz.can?(context.owner, :edit_content, page) ->
        {:ok, Map.put(context, :authorized_by, context.owner)}

      context.for != nil and Authz.can?(context.for, :edit_content, page) ->
        {:ok, Map.put(context, :authorized_by, context.for)}

      true ->
        {:error, "#{who(context)} isn't allowed to suggest changes on this page."}
    end
  end

  # A session that suggests changes may only change its copy of the page.
  defp writable(%{session: %Backend.Agents.Session{mode: "suggest"} = session}, block) do
    case Backend.Agents.open_branch(session) do
      nil ->
        {:error,
         "Your suggestions in this session were already reviewed; wait for the next message."}

      branch ->
        pages =
          if block.id == branch.branch_page_id,
            do: [block.id],
            else: Blocks.containing_page_ids(block.workspace_id, [block.id])

        if pages == [branch.branch_page_id],
          do: :ok,
          else:
            {:error,
             "This session suggests changes: change the copy of the page, page id #{branch.branch_page_id}, not other pages. Tables and child pages can't be changed in a suggestion."}
    end
  end

  defp writable(_context, _block), do: :ok

  defp submit(context, workspace_id, operations) do
    opts =
      cond do
        context[:authorized_by] ->
          base = [authorized_by: context.authorized_by]
          if context.for && context.for.id != context.authorized_by.id,
            do: [{:on_behalf_of, context.for} | base],
            else: base

        context.for ->
          [on_behalf_of: context.for]

        true ->
          []
      end

    opts =
      case context[:session] do
        %Backend.Agents.Session{trigger_depth: depth} when is_integer(depth) and depth > 0 ->
          [{:trigger_depth, depth} | opts]

        _ ->
          opts
      end

    case PageWrites.submit(context.user, workspace_id, operations, context.origin, opts) do
      {:ok, transaction} ->
        if match?(%{session: %Backend.Agents.Session{mode: "suggest"}}, context),
          do: Backend.Agents.suggested!(context.session)

        {:ok, transaction}

      {:error, _} ->
        {:error, "#{who(context)} isn't allowed to change this."}
    end
  end

  defp who(%{for: %{name: name}, user: user}), do: "#{user.name} (for #{name})"
  defp who(context), do: context.user.name

  defp op(command, id, path, args),
    do: %{
      "command" => command,
      "pointer" => %{"table" => "block", "id" => id},
      "path" => path,
      "args" => args
    }

  defp record_session_change(%{session: %Backend.Agents.Session{} = session}, data) do
    Backend.Agents.record_change(session, data)
    :ok
  rescue
    _ -> :ok
  end

  defp record_session_change(_context, _data), do: :ok

  defp page_change_target(%Block{} = block) do
    page =
      if block.type == :page do
        block
      else
        case Blocks.containing_page_ids(block.workspace_id, [block.id]) do
          [page_id | _] -> Repo.get(Block, page_id) || block
          _ -> block
        end
      end

    case Repo.get_by(Backend.Branches.Branch, branch_page_id: page.id) do
      %Backend.Branches.Branch{} = branch ->
        source = Repo.get(Block, branch.page_id)

        %{
          "pageId" => branch.page_id,
          "pageTitle" => (source && source.text) || page.text || "Untitled",
          "branchId" => branch.id,
          "branchPageId" => branch.branch_page_id,
          "branchName" => branch.name,
          "targetPageId" => branch.branch_page_id
        }

      nil ->
        %{
          "pageId" => page.id,
          "pageTitle" => page.text || "Untitled",
          "targetPageId" => page.id
        }
    end
  end

  defp preview_suggestion_items(branch, changes) do
    Enum.map(changes, fn change ->
      case change["op"] do
        "add" ->
          %{
            "op" => "add",
            "type" => change["type"] || "text",
            "text" => truncate_change(change["text"] || "")
          }

        "update" ->
          orig_id = change["block_id"]
          orig = is_binary(orig_id) && Repo.get(Block, orig_id)

          %{
            "op" => "update",
            "type" => change["type"] || (orig && to_string(orig.type)) || "text",
            "beforeText" => truncate_change((orig && orig.text) || ""),
            "afterText" => truncate_change(change["text"] || "")
          }

        "delete" ->
          orig_id = change["block_id"]
          orig = is_binary(orig_id) && Repo.get(Block, orig_id)

          %{
            "op" => "delete",
            "type" => (orig && to_string(orig.type)) || "text",
            "beforeText" => truncate_change((orig && orig.text) || "")
          }

        _ ->
          _ = branch
          %{"op" => "update", "text" => ""}
      end
    end)
  end

  defp row_title_from_values(values, fields) do
    case Enum.find(fields, &(&1.type == :title)) do
      %Field{name: name, id: id} ->
        found =
          Enum.find_value(values, fn {k, v} ->
            key = to_string(k)
            if key == id or String.downcase(key) == String.downcase(name), do: v
          end)

        if is_binary(found) and String.trim(found) != "", do: String.trim(found), else: nil

      nil ->
        nil
    end
  end

  defp preview_table_values(values, fields, existing_row) do
    by_name = Map.new(fields, &{String.downcase(&1.name), &1})
    by_id = Map.new(fields, &{&1.id, &1})

    values
    |> Enum.take(8)
    |> Enum.flat_map(fn {k, raw_after} ->
      field = Map.get(by_name, String.downcase(to_string(k))) || Map.get(by_id, to_string(k))

      if field do
        before_val =
          if existing_row do
            raw_before =
              if field.type == :title,
                do: existing_row.title,
                else: Map.get(existing_row.cell_values || %{}, field.id)

            format_change_cell(field, raw_before)
          end

        after_val = format_change_cell(field, raw_after)

        [
          %{
            "field" => field.name,
            "before" => before_val,
            "after" => after_val
          }
        ]
      else
        []
      end
    end)
  end

  defp format_change_cell(_field, nil), do: nil

  defp format_change_cell(%Field{type: type} = field, val) when type in [:select, :status] do
    if is_binary(val), do: option_name_for(field, val), else: to_string(val)
  end

  defp format_change_cell(%Field{type: :multi_select} = field, vals) when is_list(vals) do
    Enum.map_join(vals, ", ", &option_name_for(field, &1))
  end

  defp format_change_cell(_field, val) when is_binary(val), do: truncate_change(val)
  defp format_change_cell(_field, val), do: truncate_change(inspect(val))

  defp truncate_change(text) when is_binary(text) do
    if String.length(text) > 200, do: String.slice(text, 0, 200) <> "…", else: text
  end

  defp truncate_change(_), do: ""
end
