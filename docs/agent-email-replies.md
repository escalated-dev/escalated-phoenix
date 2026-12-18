# Agent reply by email

Staff can answer a ticket notification from their own mailbox. The reply
posts on the ticket as them, and the customer is emailed as for a reply typed
in the app. Off by default.

## Turning it on

Inbound email has to work first (see [inbound email](email.md#inbound-email)),
then:

```elixir
config :escalated,
  email_inbound_secret: System.fetch_env!("ESCALATED_INBOUND_SECRET"),
  email_domain: "support.example.com",  # the domain your inbound provider receives
  agent_replies: [enabled: true]
```

The inbound secret signs the reply addresses, so without it no agent address
is issued and the options are left out of the Settings page with a note. The
other options can be set in config or on **Admin > Settings**; a value saved
there wins over config. Once the page has been saved, changing config has no
effect until the setting is changed back on the page.

| Setting key | Config | Default |
|---|---|---|
| `agent_replies_enabled` | `agent_replies: [enabled:]` | `false` |
| `agent_replies_require_authentication` | `agent_replies: [require_authentication:]` | `true` |
| `agent_replies_allowed_domains` | `agent_replies: [allowed_domains:]` (list or comma-separated) | `[]` (any domain) |
| `agent_replies_notify_on_rejection` | `agent_replies: [notify_on_rejection:]` | `true` |
| `agent_replies_trusted_authserv_ids` | `agent_replies: [trusted_authserv_ids:]` (list or comma-separated) | `[]` (no header trusted) |
| `reopen_on_requester_reply` | `reopen_on_reply: [requester:]` | `"always"` |
| `reopen_on_agent_reply` | `reopen_on_reply: [agent:]` | `"never"` |
| `strip_quoted_requester_replies` | `strip_quoted_requester_replies:` | `false` |

`agent_replies` and `reopen_on_reply` take a keyword list or a map; a key left
out keeps its default, and an unknown reopen mode falls back to the default.
Reopen modes are `"always"`, `"resolved_only"` and `"never"`.

## What changes in outgoing mail

While the option is on, every ticket notification sent to a staff member
(agent or admin) who is not the ticket's requester carries a Reply-To bound to
that person:

```
reply+{ticket_id}.a{user_id}.{mac}@{email_domain}
mac = first 16 hex characters of HMAC-SHA256("{ticket_id}|{user_id}|agent", email_inbound_secret)
```

Customers, followers who are not staff, and staff who are the requester keep
the ticket's Reply-To (`reply+{ticket_id}.{hmac8}@{email_domain}`). With the
option off, every notification keeps exactly the Reply-To it had before.

Notifications also start with a marker line, `##- Reply above this line -##`,
and staff copies add: "Reply to this email to answer the customer, or start
with #note for an internal note." Staff copies of the new-ticket, assignment,
status, escalation and SLA emails then also quote the ticket description, so
there is something to answer. The marker is added only while agent replies or
requester stripping are on. These lines are English only, like the rest of
the notification emails.

User ids are written into the address as they are, so they must match
`[A-Za-z0-9-]{1,64}`; a user whose id does not keeps the ticket's Reply-To.
With UUID ids the local part is about 70 characters, over the 64 that RFC 5321
allows. Many servers accept longer local parts, but send a test reply through
your inbound provider and your agents' mail clients before relying on it.

## What happens to an incoming reply

A message whose recipient (the parser's `to_email`, then `To`,
`Delivered-To` and `X-Original-To`) has the agent address shape is handled
here and never opens a ticket. An out-of-office reply (`Auto-Submitted`
other than `no`, `X-Autoreply`, `X-Autorespond`, or `Precedence` of `bulk`,
`junk` or `auto_reply`) is ignored with no notice. Then, in order:

| Check | Rejection reason | Notice |
|---|---|---|
| The address MAC verifies | `invalid_address` | no |
| The user it names exists | `unknown_user` | no |
| The ticket it names exists | `ticket_not_found` | yes |
| `From` equals the user's stored email (case-insensitive) | `sender_mismatch` | yes |
| The user is an agent or admin and can see the ticket (department visibility applies); with roles on, they also hold `reply.create`, or `reply.create_internal` for a `#note` | `no_access` | yes |
| The `From` domain is in `allowed_domains`, when the list is set | `domain_not_allowed` | yes |
| Sender authentication passes, when `require_authentication` is on | `not_authenticated`, or `authentication_not_configured` for header results with no trusted authserv-id set | yes |
| Text is left after the quoted history is cut | `empty_body` | yes |

Identity comes from the signed address. `From` and sender authentication only
confirm it.

The webhook answers `{"status": "rejected", "reason": ...}` (or
`"ignored"`) and the rejection is logged as a warning. The notice goes to
the address stored on the user's account, never to the `From` address, at
most three per person per hour (through `Escalated.RateLimiter`, or your
`:rate_limit_backend`), and only while `notify_on_rejection` is on. It is
marked `Auto-Submitted: auto-generated` and has no Reply-To, so answering it
cannot post anything.

An accepted reply is posted with `TicketService.reply/2` as the agent, so the
requester is emailed as usual. Attachments behave as on the requester path:
provider-hosted ones are returned in `pending_attachment_downloads`. The
ticket's status then follows `reopen_on_agent_reply` (default `never`).

### Internal notes

If the first non-empty line of the reply is `#note` (on its own, any case),
that line is removed and the rest is saved as an internal note. Notes notify
no customer and never reopen the ticket.

### An agent writing to the ticket's address

A staff member who replies to the ticket's own Reply-To (for example a copy
they received before the option was on) gets the behaviour from before: the
message opens a new ticket. Only the agent address posts.

## Sender authentication

The rule: DMARC passes for the `From` domain, or SPF and DKIM both pass for
domains aligned with it. "Aligned" is the `From` domain itself or a subdomain
of it (DMARC's relaxed mode without the public suffix list).

Which results count:

- **SES receipt verdicts** come from the signed Amazon SNS notification.
  The webhook authenticates the relay using `X-Escalated-Inbound-Secret`.
  The relay must verify the SNS signature and expected topic before adding
  that header and forwarding the notification. Use the AWS SNS message
  validator for the topic's signature version. The relay also handles SNS
  subscription confirmation.
- **An `Authentication-Results` header** (Postmark, Mailgun) counts only when
  its authserv-id, the name at the start of the header, is in
  `trusted_authserv_ids`. Only the first such header on the message is read.
  With the list empty no header counts: while `require_authentication` is on,
  those replies are rejected as `authentication_not_configured` and the agent
  is told an administrator has to finish the setup.

This fails closed on purpose. A provider that does not add an
`Authentication-Results` header of its own passes on the headers that came
with the message, so the first one can be one the sender wrote, saying
`dmarc=pass`.

| Adapter | Source |
|---|---|
| SES | `receipt.spfVerdict`, `dkimVerdict` and `dmarcVerdict`. The SPF domain is `mail.source`; a DKIM domain is known only when the message has exactly one `DKIM-Signature`, so in practice SES replies pass on DMARC. |
| Postmark | The first `Authentication-Results` in the payload's `Headers` list. |
| Mailgun | The first `Authentication-Results` in `message-headers`. |

**Postmark and Mailgun** may not add an `Authentication-Results` header that
can be trusted. Either put a receiving mail server of your own in front that
writes one and list its authserv-id, or keep `require_authentication` on and
take agent replies through SES. Turning `require_authentication` off leaves
the signed address and the `From` check as the only protection.

## Quoted history

An agent's emailed reply is always cut at the quoted message. A requester's is
cut when `strip_quoted_requester_replies` is on; new tickets are never cut, so
a forwarded message keeps its history.

The cut is made at the first of:

1. the marker line (any line between `##-` and `-##`);
2. `-----Original Message-----`;
3. `On <date>, <name> wrote:`, also wrapped over two or three lines or quoted with `>`;
4. Outlook's `From:` line followed within four lines by `Sent:` or `Date:`, with the `____` rule above it.

Items 2 to 4 are also recognised in German, French, Spanish, Dutch and
Italian. HTML-only replies are cut at Gmail's `gmail_quote`, Apple Mail's
`blockquote type="cite"`, Outlook's `divRplyFwdMsg` / `appendonsend` or
border-top header block, or text matching the lines above; markup above the
cut is kept. If nothing is left above the cut, a requester's reply is kept
whole and an agent's is rejected (`empty_body`).

## Provider retries

Run the inbound receipts migration before upgrading. The webhook stores a hash of
the normalized sender and Message-ID with the outcome and record IDs per tenant.
The receipt and ticket or reply commit together. Failed writes can retry, and
deliveries with no ID remain independent. A retry returns the previous outcome
without sending another notice or queuing attachment downloads again.

## Hosts that call the inbound service directly

`Escalated.Services.Email.Inbound.Service.process/4` reads these keys when the
options carry `agent_replies.enabled` and `inbound_secret`: lookup
`get_user/1` and `can_reply?/3` (`:reply` or `:note`), writer
`add_agent_reply/3`, `reopen/2` and `notify_rejection/1`. The default
controller supplies all of them.

## SES mail stored in S3

Verify the SNS signature and configured topic at the relay before adding the shared secret.

For an SES receipt rule that stores raw MIME in S3, send its notifications to the
configured SNS topic. Restrict who can publish to that topic. Grant the reader
`s3:GetObject` only on the mail prefix. Use a dedicated bucket with no unrelated
files. The reader expects raw MIME and cannot decrypt SES client-side encryption.

Set `ESCALATED_SES_S3_BUCKET` to that exact bucket and `ESCALATED_SES_S3_REGION`
to its region. Use `ESCALATED_SES_S3_KEY`, `ESCALATED_SES_S3_SECRET` and optionally
`ESCALATED_SES_S3_SESSION_TOKEN`, or the standard `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`. Keep credentials outside source control.

Inline content takes precedence. With no bucket or a different bucket, the
adapter makes no S3 request and retains its previous behavior. For the configured
bucket, a failed, incomplete, empty or oversized read (over 40 MiB) returns HTTP
500 so SNS can retry before a ticket is created.
