# Bonfire RSS: an extension architecture walkthrough

`bonfire_rss` is a small but complete Bonfire Social extension: it adds a feed preset, two header components, an import source, background jobs, subscriptions, and tests without adding a database schema or a route. This write-up follows those seams so you can reuse them in your own extension.

This extension **imports** external RSS/Atom feeds. Bonfire's separate outbound RSS/Atom feeds for profiles and public feed presets are documented in [`docs/user_guides/rss.md`](../../docs/user_guides/rss.md).

## What it does

- Adds `/feed/rss`, the **External feeds** preset, listing imported posts tagged `#rss` and excluding likes, votes, follows, and requests.
- Puts **Add an RSS feed** in that feed's header. The modal accepts an RSS or Atom URL and offers **Publish as a bot instead of you**.
- Stages each entry, then imports it in an Oban job with its title, markup, source link, and original publication date. Existing canonical links are skipped rather than imported again.
- Always keeps header subscriptions in sync for the signed-in user. The generic importer adds the same choice as **Regularly check and import updates**; the default interval is daily (1,440 minutes).
- Can publish through one instance-wide `RSS bot` service character instead of the subscriber, and persists that choice for later syncs.
- Adds **My feeds**, linking to the **Kept in sync** list at `/settings/user/import`.

The main flow is:

```text
URL → detect/fetch → Floki parse → staged files → Oban materialize job
    → one job per entry → publish_imported/3 → #rss post → /feed/rss
                                      ↘ per-user subscription → later syncs
```

## Filtering architecture

The `design/filtering` branch adds [the per-subscription filtering architecture](docs/filtering-architecture.md): extension-only include/exclude phrases persisted in existing subscription `stage_options` and applied before import jobs are queued. That branch changes documentation only; it does not implement filtering.

## Architecture map

Bonfire extensions are Mix dependencies, not plugins loaded from arbitrary directories. [`mix.exs`](mix.exs) names the `:bonfire_rss` OTP app, enables the Surface compiler, and loads dependency declarations through `Mess`; [`deps.git`](deps.git) needs only three Bonfire dependencies:

```elixir
bonfire_common = "https://github.com/bonfire-networks/bonfire_common"
bonfire_ui_common = "https://github.com/bonfire-networks/bonfire_ui_common"
bonfire_posts = "https://github.com/bonfire-networks/bonfire_posts"
```

During development, the app root's `config/current_flavour/deps.path` maps `bonfire_rss = "extensions/bonfire_rss"`. The flavour's `config/current_flavour/deps.git` also carries a `bonfire_rss` entry so the flavour declares it as a dependency; use the appropriate repository URL when distributing your own extension.

| File | Layer | Responsibility |
| --- | --- | --- |
| [`lib/integration.ex`](lib/integration.ex) | Extension identity | `Bonfire.Rss` uses `declare_extension/2` to contribute the name, icon, description, and default navigation. It also exposes `repo/0`. |
| [`lib/runtime_config.ex`](lib/runtime_config.ex) | Runtime configuration | Implements `Bonfire.Common.ConfigModule`; configures sanitising/group delivery and contributes the `:rss` feed preset, including `page_header_aside`. |
| [`lib/import/rss.ex`](lib/import/rss.ex) | Domain/import framework | Implements `Bonfire.Common.ImportModule`: link detection, fetch, parse, staging, materialization, and `perform_import/3`. |
| [`lib/bot.ex`](lib/bot.ex) | Domain identity | Gets or creates the single `RSS bot` service character on first use. It has no account, cannot sign in, and is unlisted. |
| [`lib/web/rss_live_handler.ex`](lib/web/rss_live_handler.ex) | Web events | Shared `Bonfire.Rss.LiveHandler` for the namespaced `"Bonfire.Rss:subscribe"` event, including authentication and error flash messages. |
| [`lib/web/components/rss_subscribe_button_live.ex`](lib/web/components/rss_subscribe_button_live.ex) + [`.sface`](lib/web/components/rss_subscribe_button_live.sface) | Stateless Surface UI | Renders `OpenModalLive`, the URL input, bot checkbox, and `phx-submit`. |
| [`lib/web/components/rss_my_feeds_button_live.ex`](lib/web/components/rss_my_feeds_button_live.ex) + [`.sface`](lib/web/components/rss_my_feeds_button_live.sface) | Stateless Surface UI | Renders a `LinkLive` to `/settings/user/import`, guarded by `:if={current_user_id(@__context__)}`. |
| [`lib/migrations.ex`](lib/migrations.ex) | Data boilerplate | Empty generated migration helper. This feature stores posts and subscriptions through existing extensions, so it defines no schema or migration of its own. |

`config/runtime.exs` calls `Bonfire.Rss.RuntimeConfig.config/0`; the `ConfigModule` behaviour also makes runtime configuration discoverable at application startup. There is no new Bonfire Settings form: the extension's two settings are OTP config populated from `BONFIRE_RSS_POST_INTO_GROUP` and `BONFIRE_RSS_SANITISE`.

## The import pipeline, piece by piece

### 1. Detection and staging

`detect_link/2` gives a direct `application/rss+xml` or `application/atom+xml` answer score 100. A web page's declared alternate feeds receive score 90. `stage_link/2` validates an HTTP(S) URL and fetches through `Bonfire.Common.HTTP`; `stage/1` also permits a local file, which makes parser tests simple.

`Floki.parse_document!/1` handles both RSS and Atom. Staging writes `items_index.term` plus one `items/<n>.term` file per importable entry, then schedules staging-directory cleanup. Materialization and jobs therefore read small files instead of parsing the whole feed again. The current implementation reads the initial feed body whole into memory, and an already imported link is skipped rather than updated.

### 2. From item options to persistent bot authorship

The staged item declares this real option:

```elixir
[%{key: :as_bot, label: l("Publish as a bot instead of you"), default: false}]
```

The rest of the chain is easy to miss because it crosses framework boundaries:

1. `Import.queue_import/6` records ticked option names in its materialize-job args.
2. The framework's private `option_flags/4` matches those names against options actually offered, producing `as_bot: true` and leaving out options the user was not offered.
3. `materialize/3` turns that into `%{"dir" => dir, "n" => n, "as_bot" => true}` for each entry job.
4. `perform_import/3` selects `Bot.user()` instead of `opts[:current_user]`, then calls `Bonfire.Posts.publish_imported/3`.
5. `Import.keep_importing/4` persists the remaining options on the user's subscription. `Subscriptions.sync/1` later converts the saved strings back to existing atoms and passes them to `import_staged/3`, so every sync replays `as_bot: true`.

The header always adds `"keep_importing"` in `ticked_keys/1`; it adds `"as_bot"` only when checked. Publishing itself appends the entry's source link and `#rss`, and `publish_imported/3` backdates the object and records its canonical URL.

## How it was built

The implementation follows [`docs/building/create-a-new-extension.md`](../../docs/building/create-a-new-extension.md):

1. **Generate the skeleton** with `just mix bonfire.gen.extension bonfire_rss`, keeping the conventional Mix, integration, runtime-config, support-case, and licence files.
2. **Declare dependencies and enable the extension** in the flavour's dependency files and `config/current_flavour/deps.path`. A local directory alone does not register it with Mix.
3. **Declare integration and runtime config** with `declare_extension/2` and `Bonfire.Common.ConfigModule`. Add only extension-owned config; reuse existing repositories and contexts.
4. **Register the feed preset** with a plain filter map. The loader validates it as `FeedFilters`, while `bonfire_social` does not need to reference this extension.
5. **Implement the import behaviour**, starting with pure staging/materialization, then the Oban-performed `perform_import/3` callback and subscription options.
6. **Add stateless components and one shared LiveHandler**. `use Bonfire.UI.Common.Web, :stateless_component` supplies Surface helpers; the handler uses `:live_handler`.
7. **Wire the existing feed route and settings page**, then exercise the complete flow rather than introducing a parallel page.
8. **Add backend and LiveView tests** before manual verification, using local fixtures and mocked HTTP.

### Decisions and rejected alternatives

| Decision | Why this shape |
| --- | --- |
| Preset `assigns: page_header_aside` | `FeedsLive` already merges preset assigns and its layout renders these components. Editing `FeedsLive` or `FeedDetailsButtonLive` would couple generic social UI to RSS. |
| `filters: %{tags: ["rss"], time_limit: 0}` | The existing tag filter expresses exactly the desired query. A `base_query_fun` would duplicate feed machinery and also prevent the preset from being saved as a custom feed in `FeedsLive`. |
| Per-user subscriptions | Ownership and **My feeds** stay meaningful. The framework's `scope: :instance_wide` path is restricted to instance block-list imports, not RSS posts. |
| Bot choice as item options | Reuses validated `option_flags/4`, job args, and subscription persistence instead of adding a parallel setting or a second import operation. |
| Reuse `/settings/user/import` | It already lists, syncs, changes intervals for, and stops subscriptions. A `/rss/subscriptions` page would duplicate that UI and require routing work; `/feed/:tab` already belongs to `FeedsLive`. |
| `Floki` + small RFC 822 parser | Floki already parses the XML/HTML shapes needed here. `DatesTimes.to_date_time/1` handles ISO 8601 but not RSS `pubDate`, so `rfc822_date/1` normalises it to ISO first instead of adding a date dependency. |

The feed/header connection is only configuration:

```elixir
page_header_aside: [
  {Bonfire.Rss.Web.RssMyFeedsButtonLive, []},
  {Bonfire.Rss.Web.RssSubscribeButtonLive, []}
]
```

The modal submits a Module:event string, while the handler—not the component—owns authorisation:

```elixir
form_opts={%{"phx-submit" => "Bonfire.Rss:subscribe"}}

with %{} = user <- current_user_required!(socket),
     {:ok, staged} <- Import.stage_link_or_detect(link, :rss),
     {:ok, _job} <-
       Import.queue_import(user, staged, [:items], ticked_keys(params), %{}, []) do
```

`Bonfire.UI.Common.LiveHandlers` splits `"Bonfire.Rss:subscribe"` and delegates `"subscribe"` to `Bonfire.Rss.LiveHandler`, so any component can reuse the event without defining its own callback.

## Testing the extension

The suite contains **18 tests**: [`test/import/rss_test.exs`](test/import/rss_test.exs) defines `Bonfire.Rss.ImportTest` with **14 backend tests** using `Bonfire.Rss.DataCase`; [`test/web/rss_subscribe_test.exs`](test/web/rss_subscribe_test.exs) defines `Bonfire.Rss.Web.SubscribeTest` with **4 UI tests** using `Bonfire.Rss.ConnCase`. Both use `async: false`; they mock HTTP and drain shared background work.

- Backend coverage: RSS and Atom staging, CDATA/entities, time zones and missing dates, GUID and alternate-link selection, invalid inputs, detection scores, materialized jobs, bot args, canonical-link deduplication, `#rss` feed filtering, daily subscriptions, and persisted bot authorship.
- UI coverage: header buttons and **My feeds**, bot publishing from the modal, a useful fetch error with no subscription, and imported entries appearing after a fresh `/feed/rss` visit.
- [`test/fixtures/feed_rss.xml`](test/fixtures/feed_rss.xml), [`feed_atom.xml`](test/fixtures/feed_atom.xml), and [`page.html`](test/fixtures/page.html) make parsing deterministic. `Tesla.Mock.mock/1` serves those bodies only at the expected test URL and returns 404 elsewhere.

Imports have two job levels: the first materializes the staged import and creates the subscription; recursive jobs publish entries. Drain the whole queue before asserting either result:

```elixir
assert %{success: _, failure: 0} =
         Oban.drain_queue(queue: :import, with_recursion: true)
```

The UI's feed contents also load after mount. Its `wait_for/3` helper renders, checks for text, then retries up to 50 times with `Process.sleep(100)` rather than sleeping once and hoping the work finished. Drain Oban for database assertions; poll LiveView for rendered assertions.

From the app root, `test/test_helper.exs` calls `Bonfire.Common.Testing.configure_start_test(migrate: true)`, which creates/migrates the test database and configures ExUnit and the SQL sandbox. The build/test/manual workflow used for this extension is:

```sh
MIX_ENV=dev FLAVOUR=community just mix compile
MIX_ENV=test TEST_UI_ASYNC=no mix test extensions/bonfire_rss/test/import/rss_test.exs extensions/bonfire_rss/test/web/rss_subscribe_test.exs
FLAVOUR=community SERVER_PORT=4010 just dev
```

The last command serves the community flavour at `http://localhost:4010`; sign in, open `/feed/rss`, subscribe to a public test feed, and inspect **My feeds** and `/settings/user/import_status`.

## Gotchas and lessons learned

- **CDATA markers can survive parsing** — `first_text/2` calls `unmarshal_cdata/1` in [`lib/import/rss.ex`](lib/import/rss.ex). Mochiweb keeps markers around text-only CDATA (such as titles), though it drops them around markup.
- **RFC 822 is not ISO 8601** — `rfc822_date/1` maps month and zone names, adds missing seconds, and only then calls `DatesTimes.to_date_time/1`. Invalid dates become `nil`.
- **Backdated imports need `time_limit: 0`** — [`lib/runtime_config.ex`](lib/runtime_config.ex) disables the normal 30-day default. Otherwise old feed entries import successfully but remain outside the preset's time window.
- **Plain text and markup need different entity handling** — `plain_text/2` decodes titles/authors so storage does not escape `&amp;` a second time; bodies stay markup for the sanitiser. The integration test confirms a stored title is HTML-escaped once (`Script Dependencies &amp; Third Parties`) and decodes back to the original.
- **Submitting does not create a subscription synchronously** — subscription creation happens inside the materialize Oban job. Drain recursively before querying it, and poll when asserting asynchronously rendered feed content.
- **Module:event strings pass the guest guard** — `Bonfire.UI.Common.LiveHandlers` permits a binary event containing `:` before delegation. `current_user_required!(socket)` in [`lib/web/rss_live_handler.ex`](lib/web/rss_live_handler.ex) is therefore a security boundary, not optional decoration.
- **`l/1` in `RuntimeConfig` runs at boot** — config strings are evaluated under the default locale. Bonfire relocalises known display keys such as `name`, `description`, and `feedback_title` at display time; do not assume boot-time `l/1` alone provides per-request translation.
- **Header aside order is significant** — the layout renders the list in order, and `FeedsLive.configure_widgets/1` appends **About this feed**. Here the order is My feeds, subscribe, then details; its heading code removes old details buttons before rebuilding to avoid duplicates.
- **Registration is per flavour** — check both `config/current_flavour/deps.path` for local development and the flavour's `deps.git` for dependency declaration when an extension does not appear.

## Try it, then build your own

1. Register and compile the extension, then run the dev command above.
2. Visit `/feed/rss`, add an RSS/Atom URL, optionally choose bot authorship, and watch `/settings/user/import_status`.
3. Open `/settings/user/import` to change the interval, sync now, or stop syncing. Stopping leaves already imported posts in place.
4. Optionally set `BONFIRE_RSS_POST_INTO_GROUP` to deliver into a group, or `BONFIRE_RSS_SANITISE` to `strict`, `page`, `unsafe`, or the default `imported`. Treat `unsafe` as trusting the feed's HTML completely.

To adapt the architecture:

- [ ] Generate a conventional extension and register it in the active flavour.
- [ ] Put identity in `integration.ex` and extension-owned runtime defaults in a `ConfigModule`.
- [ ] Prefer an existing feed filter and `page_header_aside` over editing generic feed UI.
- [ ] Implement `Bonfire.Common.ImportModule` when the import picker, Oban status page, and subscriptions should come for free.
- [ ] Pass durable per-item choices through declared options; authorise every event in its LiveHandler.
- [ ] Reuse existing routes/settings where their ownership model already fits.
- [ ] Test parsing separately, then drain Oban and test the complete UI flow.

Useful repository docs:

- [`docs/building/create-a-new-extension.md`](../../docs/building/create-a-new-extension.md) — generation, local registration, and distribution.
- [`docs/building/add-an-extension-settings.md`](../../docs/building/add-an-extension-settings.md) and [`docs/topics/SETTINGS_SYSTEM.md`](../../docs/topics/SETTINGS_SYSTEM.md) — settings declarations, scopes, and UI.
- [`docs/building/HOWTO_add_feed_preset.md`](../../docs/building/HOWTO_add_feed_preset.md) — feed filters, permissions, and assigns.
- [`docs/building/routing.md`](../../docs/building/routing.md) — adding a route when reuse is not enough.
- [`docs/user_guides/rss.md`](../../docs/user_guides/rss.md) — Bonfire's outbound RSS/Atom feeds.

Framework references for deeper reading: [`deps/bonfire_common/lib/import/import.ex`](../../deps/bonfire_common/lib/import/import.ex), [`deps/bonfire_common/lib/modularity/extension_behaviours/import_module.ex`](../../deps/bonfire_common/lib/modularity/extension_behaviours/import_module.ex), [`deps/bonfire_social/lib/import/subscriptions.ex`](../../deps/bonfire_social/lib/import/subscriptions.ex), [`deps/bonfire_ui_social/lib/views/feeds/feeds_live.ex`](../../deps/bonfire_ui_social/lib/views/feeds/feeds_live.ex), and [`deps/bonfire_ui_common/lib/web.ex`](../../deps/bonfire_ui_common/lib/web.ex).

## Copyright and License

Copyright (c) 2025 Bonfire Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but
WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
Affero General Public License for more details.

You should have received a copy of the GNU Affero General Public
License along with this program.  If not, see <https://www.gnu.org/licenses/>.
