<p align="center"><sub>
  <a href="docs/translations/README.ar.md">العربية</a> ·
  <a href="docs/translations/README.de.md">Deutsch</a> ·
  <b>English</b> ·
  <a href="docs/translations/README.es.md">Español</a> ·
  <a href="docs/translations/README.fr.md">Français</a> ·
  <a href="docs/translations/README.it.md">Italiano</a> ·
  <a href="docs/translations/README.ja.md">日本語</a> ·
  <a href="docs/translations/README.ko.md">한국어</a> ·
  <a href="docs/translations/README.nl.md">Nederlands</a> ·
  <a href="docs/translations/README.pl.md">Polski</a> ·
  <a href="docs/translations/README.pt-BR.md">Português (BR)</a> ·
  <a href="docs/translations/README.ru.md">Русский</a> ·
  <a href="docs/translations/README.tr.md">Türkçe</a> ·
  <a href="docs/translations/README.zh-CN.md">简体中文</a>
</sub></p>

<p align="center">
  <a href="https://escalated.dev"><img src="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/logo.png" width="72" height="72" alt="Escalated"></a>
</p>

<h1 align="center">Escalated for Phoenix</h1>

<p align="center">
  Add a complete helpdesk to your Phoenix app.<br>
  Tickets, SLAs, escalation rules, an agent inbox and a customer portal, running on your own database.
</p>

<p align="center">
  <a href="https://escalated.dev"><b>Website</b></a> ·
  <a href="https://escalated.dev/docs"><b>Docs</b></a> ·
  <a href="https://escalated.dev/cloud"><b>Cloud</b></a> ·
  <a href="CHANGELOG.md"><b>Changelog</b></a>
</p>

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/inbox-dark.png">
  <img src="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/inbox-light.png" alt="The Escalated agent inbox: saved views with counts, SLA countdowns and priorities on every ticket" width="100%">
</picture>

## What it does

<table>
  <tr>
    <td width="40%">
      <h3>An inbox your agents can work in all day</h3>
      Conversation, internal notes, canned replies and SLA timers on one screen. Tickets also arrive by email through Postmark, Mailgun or SES.
    </td>
    <td width="60%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/ticket-dark.png">
        <img src="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/ticket-light.png" alt="A ticket open in the agent workspace with the reply composer">
      </picture>
    </td>
  </tr>
  <tr>
    <td width="60%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/dashboard-dark.png">
        <img src="https://raw.githubusercontent.com/escalated-dev/escalated/main/docs/assets/readme/dashboard-light.png" alt="The admin reports page with response times, CSAT and SLA breaches">
      </picture>
    </td>
    <td width="40%">
      <h3>SLAs and escalation rules you can see</h3>
      Response and resolution targets per priority with business hours, rules that escalate or reassign when they slip, and reports on breaches.
    </td>
  </tr>
</table>

## Features

<table>
<tr>
<td width="33%" valign="top">

**Tickets**
- Create, assign, reply, resolve, reopen
- Configurable status transitions
- Split a reply into a new ticket
- Snooze with automatic wake
- Tags, attachments, activity timeline

</td>
<td width="33%" valign="top">

**Agent workspace**
- Queue with filters and saved views
- Internal notes and canned responses
- Departments with auto-assignment
- Real-time updates via Phoenix PubSub

</td>
<td width="33%" valign="top">

**SLAs and routing**
- Response and resolution targets per priority
- Business hours
- Automatic breach detection
- Opt-in department and account visibility

</td>
</tr>
<tr>
<td width="33%" valign="top">

**Customers**
- Self-service portal: open, reply, track
- Verified guest access with expiring grants
- Embeddable widget with KB search
- Knowledge base, on or off

</td>
<td width="33%" valign="top">

**Email**
- Notifications through your Swoosh mailer
- Inbound via Postmark, Mailgun, SES
- Agents can answer by replying to the email
- Correct threading in mail clients
- Branded templates

</td>
<td width="33%" valign="top">

**Admin and tenancy**
- Departments, SLA policies, tags, reports
- Admin inside your own admin panel
- Merchant tenancy with staff seats
- Attachments on configurable storage

</td>
</tr>
</table>

<p align="center"><sub><a href="docs/features.md">Every feature in detail</a></sub></p>

<p align="center">
  <a href="https://www.phoenixframework.org"><img src="https://img.shields.io/badge/Phoenix-FD4F00?style=for-the-badge&logo=phoenixframework&logoColor=white" alt="Phoenix"></a>
  <a href="https://elixir-lang.org"><img src="https://img.shields.io/badge/Elixir_1.18+-4B275F?style=for-the-badge&logo=elixir&logoColor=white" alt="Elixir 1.18+"></a>
  <a href="https://inertiajs.com"><img src="https://img.shields.io/badge/Inertia-9553E9?style=for-the-badge&logo=inertia&logoColor=white" alt="Inertia"></a>
  <a href="https://vuejs.org"><img src="https://img.shields.io/badge/Vue_3-4FC08D?style=for-the-badge&logo=vuedotjs&logoColor=white" alt="Vue 3"></a>
  <a href="https://github.com/escalated-dev/escalated-phoenix/releases/latest"><img src="https://img.shields.io/github/v/release/escalated-dev/escalated-phoenix?label=GitHub%20release&color=24292F&style=for-the-badge&logo=github&logoColor=white" alt="Latest escalated-phoenix release on GitHub"></a>
  <a href="https://www.npmjs.com/package/@escalated-dev/escalated"><img src="https://img.shields.io/badge/UI_on_npm-CB3837?style=for-the-badge&logo=npm&logoColor=white" alt="Shared Vue UI on npm"></a>
</p>

## Quick start

The shared agent and admin pages require `@escalated-dev/escalated` 0.12.14 or later.

```elixir
# Not on Hex yet: install the v0.3.2 release tag from GitHub.
# Once it is published: {:escalated, "~> 0.3.2", hex: :escalated_phoenix}
{:escalated, github: "escalated-dev/escalated-phoenix", tag: "v0.3.2"}
```

```bash
mix ecto.migrate -r MyApp.SupportRepo --migrations-path deps/escalated/priv/repo/migrations
```

Add the dependency to `deps` in `mix.exs`, run the package migrations, then `use Escalated.Router` in your router. Needs Elixir 1.18+ and Ecto SQL 3.14+. The [getting started guide](docs/getting-started.md) covers the router pipelines.

## Required: schedule the recurring jobs

SLA checks, escalation rules, automations, delayed actions, snooze wake-ups and chat cleanup only run when something schedules them. Add `Escalated.Scheduler` to your supervision tree after your repo, or run `mix escalated.check_sla`, `run_due_delayed_actions`, `wake_snoozed_tickets` and `mark_abandoned_chats` every minute and `evaluate_escalations`, `run_automations` and `close_idle_chats` every five minutes. Admin pages warn when the SLA check has not run for 15 minutes; `mix escalated.doctor` checks the setup. See [getting started](docs/getting-started.md#required-schedule-the-recurring-jobs).

## Learn more

- [All features](docs/features.md) · [Getting started](docs/getting-started.md) · [Configuration, UI rendering and plugs](docs/configuration.md)
- [Ticket subjects, actions, usage and translations](docs/customization.md) · [Notification and inbound email](docs/email.md) · [Agent reply by email](docs/agent-email-replies.md)
- [Access control](docs/access-control.md) · [API tokens](docs/api-tokens.md) · [Ticket access and routing](docs/ticket-access-and-routing.md)
- [Merchant and guest access](docs/merchant-and-guest-access.md) · [Embedding the widget](docs/embedding-the-widget.md)
- [Agent panel](docs/agent-panel.md) · [Embedding the admin](docs/embedding-admin.md) · [Newsletters](docs/newsletters.md) · [Connect an AI assistant (MCP)](docs/mcp.md)
- [AI assist for agents](docs/ai-assist.md) (off by default)

Escalated is also available for [Laravel](https://github.com/escalated-dev/escalated-laravel), [Rails](https://github.com/escalated-dev/escalated-rails), [Django](https://github.com/escalated-dev/escalated-django), [NestJS](https://github.com/escalated-dev/escalated-nestjs), [AdonisJS](https://github.com/escalated-dev/escalated-adonis), [Symfony](https://github.com/escalated-dev/escalated-symfony), [Go](https://github.com/escalated-dev/escalated-go), [.NET](https://github.com/escalated-dev/escalated-dotnet), [Spring](https://github.com/escalated-dev/escalated-spring), [WordPress](https://github.com/escalated-dev/escalated-wordpress) and [Filament](https://github.com/escalated-dev/escalated-filament). The UI lives in [escalated](https://github.com/escalated-dev/escalated).

## License

MIT. Copyright (c) Escalated.dev. See [LICENSE](LICENSE).
