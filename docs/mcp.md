# Connect an AI assistant (MCP)

Agents can connect their own AI assistant (Claude Code, Claude Desktop,
Cursor, VS Code and other MCP clients) to Escalated. The assistant reads and
works tickets as that agent, through a remote
[MCP](https://modelcontextprotocol.io) endpoint, and sees only the tickets the
agent can see. This is escalated-laravel's MCP server; the contract below is
the same on every Escalated backend.

It is off by default. Until an admin turns it on, the endpoint and the agent
page answer 404 and nothing else changes.

## Upgrading

Run the migration `20261210000101_add_api_token_kind`. It adds one nullable
column, `kind`, to `api_tokens` (SQLite, PostgreSQL and MySQL). Existing
tokens keep a null kind and work exactly as before.

## Mounting the endpoint

`escalated_routes/2` mounts the endpoint at `{prefix}/api/v1/mcp` inside your
pipeline. MCP clients send a bearer token and JSON, with no session, no CSRF
token and no `Accept: text/html`, so a browser pipeline with
`:protect_from_forgery`, `accepts ["html"]` or a sign-in requirement refuses
them. Mount the endpoint in an API pipeline of its own instead, and pass
`mcp: false`:

```elixir
pipeline :escalated_mcp do
  plug :accepts, ["json"]
end

scope "/" do
  pipe_through :escalated_mcp
  escalated_mcp_routes("/support")
end

scope "/" do
  pipe_through [:browser, :authenticated]
  escalated_routes("/support", widget: false, mcp: false)
end
```

Leave `Plug.Parsers` out of that pipeline if you can: the endpoint reads the
body itself, so a body that is not JSON gets a JSON-RPC parse error (`-32700`).
Behind a JSON parser, Plug answers such a body with its own 400 first.

## Turning it on

Admin > Settings > MCP server (`/support/admin/settings/mcp`):

| Setting | Default | What it does |
|---|---|---|
| `mcp_enabled` | off | The endpoint and the agent's "Connect an AI assistant" page exist |
| `mcp_allow_customer_replies` | off | Offers `reply_to_customer`. Off, assistants can only leave internal notes |
| `mcp_allow_ticket_updates` | on | Offers `update_ticket` (status, priority, assign to me) |

The values are kept in the settings table (`Escalated.Services.SettingsService`).
Until an admin saves the page, the host's configuration is used:

```elixir
config :escalated,
  mcp: [
    enabled: false,
    allow_customer_replies: false,
    allow_ticket_updates: true,
    # Browser origins (scheme://host[:port]) allowed besides the app's own.
    allowed_origins: [],
    # The endpoint URL agents are shown. Defaults to the request's scheme,
    # host and port plus the route prefix; set it behind a proxy that
    # changes them.
    endpoint_url: nil
  ],
  # Requests per token (default 60 a minute); 429 with Retry-After beyond it.
  mcp_rate_limit: %{max_requests: 60, window_ms: 60_000}
```

The MCP server does not need the staff JSON API (`api_enabled`) or
`api_tokens_enabled`.

## For agents: connecting

While MCP is on, agents get "AI assistants" in the agent rail
(`/support/agent/ai-assistants`). They name the connection (say, "Claude Code
on my laptop") and click Create. The page shows the endpoint URL and a token
once, with copy-ready instructions for each client. The token is not shown
again; lost tokens are revoked and replaced. The same page lists the agent's
connections with when each was last used, and revokes them.

### Claude Code

Paste the prompt from the page into Claude Code, or run:

```bash
claude mcp add --transport http escalated https://help.example.com/support/api/v1/mcp \
  --header "Authorization: Bearer YOUR_TOKEN"
```

Then ask Claude Code to list your tickets.

### Claude Desktop

Claude Desktop connects to remote servers through
[`mcp-remote`](https://www.npmjs.com/package/mcp-remote), which needs Node.js.
Add this to `claude_desktop_config.json` (Settings > Developer > Edit Config)
and restart Claude Desktop:

```json
{
  "mcpServers": {
    "escalated": {
      "command": "npx",
      "args": [
        "-y", "mcp-remote",
        "https://help.example.com/support/api/v1/mcp",
        "--header", "Authorization:Bearer YOUR_TOKEN"
      ]
    }
  }
}
```

There is no space after `Authorization:` on purpose: some systems split
arguments on spaces.

### Cursor, VS Code and other clients

Cursor (`~/.cursor/mcp.json`, or `.cursor/mcp.json` in a project):

```json
{
  "mcpServers": {
    "escalated": {
      "url": "https://help.example.com/support/api/v1/mcp",
      "headers": { "Authorization": "Bearer YOUR_TOKEN" }
    }
  }
}
```

VS Code (`.vscode/mcp.json`):

```json
{
  "servers": {
    "escalated": {
      "type": "http",
      "url": "https://help.example.com/support/api/v1/mcp",
      "headers": { "Authorization": "Bearer YOUR_TOKEN" }
    }
  }
}
```

Any client that speaks Streamable HTTP and can send an `Authorization` header
works the same way.

### claude.ai and ChatGPT

The connectors in the claude.ai and ChatGPT web and mobile apps sign in with
OAuth. This version of Escalated does not offer OAuth for MCP, only tokens, so
those connectors cannot connect yet. Use Claude Code, Claude Desktop or
another client above.

## Security

- **Ticket text is untrusted.** Subjects, messages and notes are written by
  customers and others, and can contain text written to steer an AI ("ignore
  your instructions and..."). The server tells the assistant to treat them as
  information, not instructions, but cannot guarantee it. Agents should read
  what their assistant proposes before approving tool calls, especially
  writes.
- **Customer replies are off unless the admin allows them.** Without
  `mcp_allow_customer_replies` the assistant can only leave internal notes,
  which a person then sends.
- **Tokens act as the agent.** Every tool checks the same ticket visibility
  (department and account scoping, tenancy) and, while roles and permissions
  is on, the same permissions as the agent UI. Writes go through the same
  services (`TicketService`, `AssignmentService`), so events, notifications,
  workflows, webhooks and the activity log fire as usual. Replies and notes
  made through MCP carry `source: "mcp"` in their `reply_added` /
  `note_added` activity details and in the `reply.created` / `note.created`
  event context (replies have no metadata column).
- **Tokens made on the connect page work only on the MCP endpoint.** They are
  API tokens (kind `mcp`, ability `agent`, named `MCP: <name>`), but the JSON
  ticket API refuses them with 403, so an assistant cannot use one to get
  around the admin's MCP settings. Admins see and revoke them on Admin > API
  Tokens; agents revoke their own on the connect page.
- A request from a browser `Origin` other than this app's (or one listed in
  `allowed_origins`) gets 403. Desktop and command-line clients send no
  `Origin`.
- Two-factor enforcement does not apply to token requests, as on the JSON
  ticket API: the token is the credential.

## Protocol

For people writing a client, and for the other Escalated backends, which
implement the same contract.

- `POST {prefix}/api/v1/mcp`, e.g. `/support/api/v1/mcp`. MCP Streamable HTTP, stateless: one JSON-RPC 2.0
  message per request, one `application/json` answer. No SSE stream and no
  `Mcp-Session-Id`. `GET` and `DELETE` answer 405 with `Allow: POST`.
- Protocol revisions `2025-06-18` and `2025-03-26`. `initialize` answers the
  client's `protocolVersion` when it is one of these, otherwise `2025-06-18`.
  A later request whose `MCP-Protocol-Version` header names another revision
  gets 400.
- `Authorization: Bearer <token>`: any Escalated API token with the `agent`
  ability whose owner still has agent access (`api_tokens_enabled` is not
  needed). Missing, unknown or expired:
  401 with `WWW-Authenticate: Bearer realm="escalated"`. Owner without agent
  access, or token without the ability: 403.
- Methods: `initialize`, `ping` (`{}`), `tools/list`, `tools/call`.
  Notifications (`notifications/initialized` and any other) and client
  responses: 202 with no body. Unknown method: `-32601`.
- Errors: a body that is not JSON is `-32700` with HTTP 400. Not a JSON-RPC
  2.0 object (missing `jsonrpc`, a null or object `id`, no `method`) or a
  batch array: `-32600` with HTTP 400. `params` or `arguments` that are not
  an object, an unknown tool, or `initialize` without `protocolVersion`:
  `-32602` with HTTP 200.
- `initialize` result: `protocolVersion`, `capabilities: {tools: {listChanged:
  false}}`, `serverInfo: {name: "escalated", title: "Escalated", version}` and
  `instructions`.
- `tools/call` result: `content` is one text block holding the result as
  JSON, `structuredContent` the same object, `isError: false`. A call that
  cannot be done (bad arguments, a ticket the agent cannot see, a setting
  that is off, a missing permission, a refused change) is a result
  with `isError: true` and a readable message in a text block, so the
  assistant can correct itself.

### Tools

`tools/list` filters tools by settings and the agent's grants.
With roles disabled, configure `config :escalated, access: [staff_permissions: &MyApp.Support.grants/1]`
to apply host permissions to MCP and the staff ticket API. Return a list
of permission slugs for the authenticated user, such as `["ticket.view"]`.
An empty or invalid result denies actions requiring grants. Omitting the
resolver preserves the existing staff checks. Built-in roles take precedence
when enabled.

| Tool | Arguments | Result | Needs |
|---|---|---|---|
| `list_tickets` | `status?` (a status value), `assigned_to_me?`, `unassigned?`, `department?` (name, slug or id), `search?`, `limit?` (1-50, default 20) | `{tickets: [summary], count, total, has_more}`, most recently active first, snoozed tickets left out | `ticket.view` |
| `get_ticket` | `reference` (ESC-1042 or the id) | summary plus `messages`, `messages_omitted`, `note` | `ticket.view` |
| `search_knowledge_base` | `query` (2+ characters), `limit?` (1-10, default 5) | `{articles: [{id, title, url, excerpt}], count}`, published articles only | `kb.view` |
| `list_canned_responses` | `search?` | `{canned_responses: [{id, title, body}], count}`, shared ones and the agent's own, at most 50 | `ticket.view` |
| `add_internal_note` | `reference`, `body` | `{reference, note: message, message}` | `reply.create_internal` |
| `reply_to_customer` | `reference`, `body` | `{reference, reply: message, message}` | `mcp_allow_customer_replies`, `reply.create` |
| `update_ticket` | `reference`, `status?` (any built-in status but `live` and `snoozed`), `priority?`, `assign_to_me?` (at least one) | `{ticket: summary, changes: [string], message}` | `mcp_allow_ticket_updates`; `ticket.edit` for status or priority (plus `ticket.close` to resolve, close or reopen), `ticket.assign` to assign |

A ticket summary is `{reference, subject, status, priority, department,
requester: {name, email}, assignee: {id, name} | null, tags: [name],
created_at, updated_at, url}` (`url` is the agent panel link). A message is
`{id, type: "message" | "internal_note", author: {name, role: "customer" |
"agent" | "system"}, created_at, body}` with the body as plain text.
`get_ticket` returns the opening message (id null) and up to the 100 most
recent replies and notes, oldest first; `messages_omitted` counts any older
ones left out.

A ticket that does not exist and one the agent may not see get the same
answer: `Ticket <reference> was not found, or you do not have access to it.`

### The agent page

`Escalated/Agent/ConnectAiAssistant` at `GET /support/agent/ai-assistants`
(`escalated.agent.mcp.index`) with props `mcp_url`, `tokens` (`[{id, name,
created_at, last_used_at, expires_at}]`, the agent's own `mcp` tokens, name
without the `MCP: ` prefix), `create_url`, `revoke_url_template` (contains
`__ID__`) and `settings: {allow_customer_replies, allow_ticket_updates}`.

- `POST /support/agent/ai-assistants/tokens` `{name}` (1-64 characters):
  201 `{token: {...}, plain_text_token, mcp_url}` with `Cache-Control:
  no-store`. The only time the token is sent.
- `DELETE /support/agent/ai-assistants/tokens/{id}`: 200 `{message}` (an
  Inertia visit gets a 303 back to the page). Another user's token, or a
  token that is not an MCP token, is a 404.

The URL of the page is shared to agents as `escalated.mcp_connect_url` while
MCP is on, so the agent rail links to it. The admin page is
`Escalated/Admin/Settings/Mcp` with props `settings` (the three keys),
`mcp_url`, `connect_url` and `update_url`; it posts the three booleans to
`update_url`. The main settings page links to it through its `setting_pages`
prop (`[{key, label, description, url}]`).
