# Email

## Poll IMAP

Schedule one job per dedicated mailbox in the correct tenant context.
Use an implicit TLS server supporting UID SEARCH with ESEARCH. Keep the
credentials in the host secret store. Disable protocol debug logging in
production since it can include message data.

```elixir
Escalated.Services.Email.Inbound.Imap.poll(
  host: "imap.example.org", port: 993, mailbox: "INBOX", limit: 25,
  username: System.fetch_env!("MAILBOX_USER"),
  password: System.fetch_env!("MAILBOX_PASSWORD"),
  save_attachments: &MyApp.InboundFiles.save/2
)
```

The poller peeks at 1 to 100 unread messages of up to 10 MiB each.
It uses the webhook routing and receipt logic. Configure the same signing
secret and trusted sender authentication settings. The attachment callback
receives the message and routing result. Validate files and store them
idempotently by message ID and part index, returning `:ok` on success.
Failures, including a missing callback for a delivery with files, leave
the message unread. Review persistent failures and oversized mail separately.

## Notification emails

Nothing is emailed until you name a mailer:

```elixir
config :escalated, mailer: MyApp.Mailer, from_email: "support@example.com"
```

Recipients, the delivery-function alternative and threading are in
[notification emails](notification-emails.md).

## Inbound email

Point your Postmark, Mailgun, or AWS SES (via SNS HTTP subscription) inbound webhook at:

```
POST /support/webhook/email/inbound?adapter=postmark
POST /support/webhook/email/inbound?adapter=mailgun
POST /support/webhook/email/inbound?adapter=ses
```

The adapter can be selected via the query parameter or the `x-escalated-adapter` header. Your provider must attach the shared secret as `x-escalated-inbound-secret`, which is compared with `Plug.Crypto.secure_compare/2` (timing-safe).

Configure the symmetric secret + mail domain (used for signed `Reply-To` + canonical `Message-ID` headers) in `config/runtime.exs`:

```elixir
config :escalated,
  email_domain: System.get_env("ESCALATED_MAIL_DOMAIN", "support.yourapp.com"),
  email_inbound_secret: System.fetch_env!("ESCALATED_INBOUND_SECRET"),
  inbound_parsers: [
    Escalated.Services.Email.Inbound.PostmarkParser,
    Escalated.Services.Email.Inbound.MailgunParser,
    Escalated.Services.Email.Inbound.SESParser
  ]
```

Register the controller route:

```elixir
scope "/support/webhook/email", Escalated.Controllers do
  pipe_through :api
  post "/inbound", InboundEmailController, :inbound
end
```

Outbound notifications carry a signed `Reply-To` (`reply+{id}.{hmac8}@{email_domain}`). Because the controller requires `email_inbound_secret`, only that signed address links an inbound message to a ticket; `Message-ID` headers and subject-reference tags are guessable and are used only by hosts that call `Escalated.Services.Email.Inbound.Service` directly without a secret.

A linked message becomes a reply only when its `From` address (case-insensitive) is the ticket's requester: the guest email, the requester's Contact email, or the requester user's email. It is posted as that requester, and only such a reply reopens a resolved or closed ticket. Staff identity is never taken from `From`; mail from anyone else, an agent's address included, opens a new ticket instead of being dropped. To let agents answer by email, turn on [agent reply by email](agent-email-replies.md), which gives each staff member a Reply-To of their own. Lookups use `Escalated.repo/0`, so with tenancy enabled they stay inside the tenant resolved for the webhook request. Have your provider enforce SPF/DKIM/DMARC as well, since `From` itself is unauthenticated.

Whether a requester's reply reopens a resolved or closed ticket follows `reopen_on_requester_reply` (default `always`), and its quoted history is kept unless `strip_quoted_requester_replies` is on; both are in [agent reply by email](agent-email-replies.md).

Unmatched messages with real content create a new ticket; SNS subscription confirmations and empty body+subject messages are skipped.

### Attachments

Files sent inline (Postmark `Content`, and the raw MIME of SES mail, whether in the notification or read from S3) go to a callback you provide, as the IMAP poller's `save_attachments` does:

```elixir
config :escalated, save_inbound_attachments: &MyApp.InboundFiles.save/2
```

It receives the message, with only its inline files in `attachments`, and the routing result (`ticket_id`, `reply_id`, `outcome`). It runs inside the delivery after the ticket or reply is written. Return `:ok`. Anything else answers HTTP 500, and for mail with a Message-ID the ticket or reply is rolled back, so the provider's retry starts clean. Validate the files and store them idempotently by message ID and part index. SES attachments follow the IMAP limits: at most 100 MIME parts and 10 MiB of files per message. Without a callback, inline files are dropped and a warning is logged. Provider-hosted files (Mailgun) are returned in `pending_attachment_downloads` for `Escalated.Services.Email.Inbound.AttachmentDownloader`.

See the [inbound email docs](https://docs.escalated.dev/inbound-email) for provider setup, the response shape, and a ready-to-paste curl test recipe.
