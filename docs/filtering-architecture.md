# Per-subscription RSS filtering

Status: implementation design. Everything shipped by this design lives in `bonfire_rss`; Bonfire core and other extensions remain unchanged.

## 1. Goals, non-goals, invariants

Goals:

1. Let each feed subscription keep its own include and exclude phrases.
2. Match title, summary/body text, author, and entry URL, case-insensitively.
3. Apply rules before item jobs are queued, so an unwanted entry never becomes a post.
4. Explain filtered entries in the existing import report.
5. Re-evaluate entries on later syncs; relaxing rules can import an entry still present in the feed.
6. Keep the subscribe flow, bot authorship, deduplication, and sync scheduling working as they do now.

Non-goals:

1. Regex, categories/tags, field-specific queries, boolean expressions, previews, or retroactive deletion.
2. Filtering uploaded one-off archives or hiding already-created posts in the `:rss` feed view.
3. Changes to core import forms, kept-link rows, schemas, feed filters, or other extensions.
4. A full subscription-management UI in v1 (see §9).

Invariants:

- `stage_options.filter` is the only durable source of filtering truth; no parallel table or setting exists.
- Staging always retains every importable feed entry. Filtering happens in `materialize/3`.
- A filtered entry produces no job, no post, and no canonical-URL dedupe record.
- An empty filtered result still saves and syncs the subscription.
- Semantics are deterministic: trim lines, discard blanks, OR phrases within a field, exclude before include.
- Already-imported entries remain imported and are never retracted by a new rule.
- Existing subscriptions without `filter` behave exactly as before.

## 2. Why this extension point works

The existing framework already supplies the whole persistence path:

1. `LiveHandler` calls `Import.stage_link_or_detect(link, :rss, filter: value)`.
2. Core `Import.stage_source/3` forwards non-transport opts to `Rss.Import.stage_link/2` and attaches them as `staged[:stage_options]` (`bonfire_common/lib/import/import.ex`).
3. `queue_import/6` serializes that staged map. Its materialize job reloads it before `import_staged/3`.
4. `import_staged/3` passes the complete staged map to `Rss.Import.materialize/3`, then calls `keep_importing/4` even when `jobs` is empty.
5. `keep_importing/4` saves `stage_options` in the source entry. `Subscriptions.sync/1` later passes those options back to `stage_archive/3`.

Thus no new storage or sync hook is needed. Do not pass phrases through `queue_import`'s `fields`: core `@source_fields` only allows `booking_site` and `interval`.

Filtering in `materialize/3`, rather than `stage_body/1`, also preserves an importable staged `:items` item when every entry is rejected. Otherwise `stage_link_or_detect/3` could try another source and `queue_import/6` could reject the empty selection.

## 3. Rule representation and pure boundary

Add one module, `Bonfire.Rss.Filter`, with no Repo, LiveView, Oban, or localisation dependencies:

```elixir
@type t :: %{include: [String.t()], exclude: [String.t()]}
@spec parse(term()) :: {:ok, t} | {:error, atom()}
@spec stage_options(t()) :: [] | [filter: map()]
@spec decision(t(), map()) :: :import | {:skip, :excluded | :not_included}
```

`parse/1` accepts `nil` or a map with atom/string `include` and `exclude` keys. Values may be newline-delimited form strings or normalized string lists from persisted options. It returns trimmed, blank-free, duplicate-free phrases while preserving their original case for a future editor. Invalid types return `{:error, :invalid_filter}` rather than raising.

`stage_options/1` returns `[]` for empty rules. Otherwise it returns one JSON-safe option, for example:

```elixir
[filter: %{"include" => ["elixir"], "exclude" => ["weekly news"]}]
```

The literal `:filter` key is compiled into the extension before sync calls `String.to_existing_atom/1`. Never turn user keys into atoms.

Limits are module attributes, enforced server-side before fetching: 4,000 UTF-8 bytes per textarea, 50 nonblank phrases per field, and 200 bytes per phrase. Return `:filter_too_large`, `:too_many_phrases`, or `:phrase_too_long`; the handler translates these to localized errors. Textarea `maxlength` is only a convenience, not validation.

## 4. Matching semantics

For each entry, test five independent normalized fields:

1. `title`;
2. HTML-stripped, entity-decoded `summary`;
3. HTML-stripped, entity-decoded `html` (body);
4. `author`;
5. `url`.

Use the already available `Floki.parse_document!/1` plus `Floki.text/1` and `HtmlEntities.decode/1`; do not match raw markup. Nil fields are empty. Compare with `String.contains?` after `String.downcase` on both field and phrase. Phrases are literal substrings, not word-boundary searches.

A phrase may contain spaces but cannot span two fields: joining title and body must not create a synthetic match. Whitespace inside a phrase is literal after trimming its ends. Both summary and body are searched because feeds sometimes put different content in them.

Decision order:

```text
any exclude phrase matches                 -> {:skip, :excluded}
include list nonempty and none matches     -> {:skip, :not_included}
otherwise                                  -> :import
```

Therefore exclude wins even when include also matches. Two whitespace-only textareas mean no rule. Blank lines are ignored and never become “match everything” phrases. Categories and publication dates are not matched; the parser does not currently produce categories.

## 5. Materialization changes

`Bonfire.Rss.Import.materialize/3` obtains rules without assuming key representation:

```elixir
options = staged[:stage_options] || staged["stage_options"] || %{}
raw_filter = options[:filter] || options["filter"]
with {:ok, rules} <- Filter.parse(raw_filter), do: ...
```

Keep current ordering: read the index, partition already-imported URLs first, then read `items/<n>.term` only for remaining candidates and apply `Filter.decision/2`. Existing canonical-URL dedupe therefore wins reporting precedence over filtering. Preserve index order in jobs.

Return the existing materialized shape. Add no filter data to job args:

```elixir
{:ok, %{jobs: jobs, skipped: already_lines ++ filter_skip_lines}}
```

Use two aggregate lines when applicable, keeping content and phrases out of reports:

```elixir
%{key: l("Feed items"), reason:
  lp("%{count} entry skipped by exclude rules",
     "%{count} entries skipped by exclude rules", count, count: count)}
%{key: l("Feed items"), reason:
  lp("%{count} entry did not match include rules",
     "%{count} entries did not match include rules", count, count: count)}
```

Invalid persisted rules return an import error and queue no item jobs; do not silently fail open. Form validation should make this path rare. `keep_importing/4` still runs after successful materialization with zero jobs, satisfying the all-filtered invariant.

A later sync re-fetches and stages the feed, so previously filtered entries are candidates again. They are not marked imported. Only entries still supplied by the publisher can arrive after rules relax; staging cleanup is not history storage.

## 6. Subscribe UI and handler

Add two optional textareas to `rss_subscribe_button_live.sface`:

- `filter_include`: **Only import entries containing**
- `filter_exclude`: **Skip entries containing**

Shared help: **One phrase per line. Matches title, text, author, or link, ignoring case. Skip rules win.** Use `l/1` for labels, help, validation, and flash messages so gettext extraction can translate them.

In `Bonfire.Rss.LiveHandler.handle_event/3`, keep `current_user_required!(socket)` as the first successful guard. Build the map from those two fixed params, call `Filter.parse/1`, then:

```elixir
Import.stage_link_or_detect(link, :rss, Filter.stage_options(rules))
```

Leave `queue_import(user, staged, [:items], ticked_keys(params), %{}, [])` unchanged. Validation errors return a flash and perform no fetch or subscription write. Blank rules pass no option. No preview request is made.

## 7. Files and test plan

V1 changes only:

- `lib/filter.ex` — new pure parser/matcher and doctests.
- `lib/import/rss.ex` — candidate filtering, skip counts, module documentation.
- `lib/web/rss_live_handler.ex` — validation and stage opts.
- `lib/web/components/rss_subscribe_button_live.sface` — two inputs and help.
- `test/filter_test.exs` — doctests and focused pure edge cases.
- `test/import/rss_test.exs` — materialize, persistence, sync, zero-match regressions.
- `test/web/rss_subscribe_test.exs` — form submission and validation.

Implement in small commits:

1. **Pure rules:** add `Filter` and doctests. Cover CR/LF, blanks, duplicates, every field, case, HTML tags/entities, exclude precedence, include OR, no cross-field phrase, nil/malformed input, and all limits.
2. **Import gate:** change `materialize/3`; extend `Bonfire.Rss.DataCase` tests using staged fixtures. Assert exact job URLs/order and skip reasons for exclude/include/both, string and atom option keys, zero matches, and already-imported precedence.
3. **Subscribe flow:** add handler/form wiring. With `Tesla.Mock`, submit through `Bonfire.Rss.ConnCase` + `render_submit`, drain `Oban.drain_queue(queue: :import, with_recursion: true)`, and assert saved `stage_options`, imported canonical URLs, blank no-op, oversized rejection, and unchanged `as_bot` behaviour.
4. **Sync proof:** add backend integration tests using the same mock/drain pattern. Prove rules survive `Subscriptions.sync/1`, filtered entries create no posts, all-filtered subscriptions survive, and resubmitting with relaxed rules imports still-listed entries.

Run from `/Users/avanonyme/Code/bonfire/bonfire-app` after implementation is present in its extension path:

```sh
cd /Users/avanonyme/Code/bonfire/bonfire-app
set -a; . ./.env; set +a
MIX_ENV=dev mix deps.compile bonfire_rss --force
MIX_ENV=test mix test extensions/bonfire_rss/test/filter_test.exs
MIX_ENV=test TEST_UI_ASYNC=no mix test extensions/bonfire_rss/test/import/rss_test.exs extensions/bonfire_rss/test/web/rss_subscribe_test.exs
```

## 8. Security, operations, compatibility

- The existing signed-in check authorizes personal subscriptions. Do not accept an arbitrary subscription id and call update APIs without an ownership check.
- Current UI passes no `scope`, so it creates personal subscriptions. Core instance-wide imports are restricted to block/ghost/silence types; do not advertise instance-wide RSS filtering or add an admin scope selector in this work.
- Fixed atoms, server byte/count limits, literal substring matching, and no user regex prevent atom exhaustion, oversized stored options, and regex backtracking DoS. Existing feed-size/network limits remain the outer resource boundary.
- No config, Settings keys, migrations, seeds, or new dependencies are needed. Rule limits are code constants, not per-instance semantics.
- Observability uses existing import `skipped` reports and Oban results. Log only counts/errors if more logging proves necessary, never entry bodies or private rule vocabularies.
- Rules are a staged-map snapshot: an edit during an in-flight import affects the next submission/sync, not that run. Same-link concurrent edits retain core's last-writer-wins behaviour.

## 9. Editing an existing subscription

**V1 uses the existing same-link resubmission fallback; the preserved-field editor is a documented follow-up.** This keeps the first change to one parser, one import gate, and one known modal. A proper editor needs subscription selection, ownership checks, prefill, and preservation tests; silently duplicating those in v1 would make a small feature disproportionately risky.

Fallback: submitting the same link with new rules replaces that RSS source entry and clears rules when both fields are blank. Caveat: it supplies no existing interval and only checked options, so interval returns to the feed/default (normally 1,440 minutes) and `as_bot` becomes false unless re-ticked. Existing validators such as ETag are also not preserved (RSS currently stores none). The UI help must state this rather than pretending resubmission is a lossless edit.

Clean follow-up, still extension-only: add `rss_filter_editor_live.ex/.sface`, open it from a new component in the RSS header configured in `runtime_config.ex`, and handle `Bonfire.Rss:update_filters` in `LiveHandler`. List only `Subscriptions.list(current_user_required!(socket))`; on submit, resolve again with `get_by_link/2` so ownership is checked at write time. Select the entry where `source == "rss"`, validate via `Filter`, then call public `Subscriptions.subscribe/2` with:

```elixir
%{
  link: data["link"], source: "rss", source_link: entry["link"],
  keys: entry["keys"], options: entry["options"],
  stage_options: updated_filter_options,
  interval: data["interval"], name: data["name"],
  etag: entry["etag"], last_modified: entry["last_modified"],
  scope: if(data["scope"] == "instance_wide", do: :instance_wide)
}
```

`subscribe/2` replaces only the matching source, retains other sources and existing `time_span`, and reschedules the tick. An optional “Sync now” action may call `sync_now/1` only on the ownership-checked subscription. Preserve `scope` in the data helper, but keep this editor personal-only until instance-wide RSS has a separately authorized, supported import path. Do not put per-subscription controls in core kept-link rows.

Follow-up tests must prove every field above survives, another source on the same subscription survives, another user's subscription cannot be edited, and `sync_now/1` applies the new rules.

## 10. Rejected alternatives, risks, open items

Rejected alternatives:

- **`stage_body/1` filtering:** breaks all-filtered source selection and couples uploads to rules they do not have.
- **`perform_import/3` filtering:** queues useless jobs, loses aggregate skip reporting, and muddies success semantics.
- **Feed-view filtering:** creates unwanted posts first, affects only one viewer/query, and lacks subscription identity on posts.
- **Boolean item option:** `option_flags/2` supports booleans such as `:as_bot`, not phrases.
- **Core `option_flags`, `@source_fields`, schema, or kept-link-row edits:** unnecessary and forbidden by the extension-only constraint.

Risks and mitigations: large feeds now require reading candidate item files and stripping HTML during materialization, so limits stay small and already-imported entries are partitioned first; no caching is added without measurements. Current RSS ignores conditional headers and returns no validators, enabling reconsideration but costing bandwidth. If ETag support arrives later, a rule change must force a fresh fetch or reuse a cached body rather than accept `304` forever.

Future regex needs compile-time validation, strict length/count limits, and an explicitly evaluated backtracking/timeout strategy; it is not a small syntax swap. A match preview and categories are also separate features.

**unverified:** exact `Floki.text/1` output for every CDATA/entity combination must be pinned by doctests/fixtures; matcher must strip/decode explicitly regardless. Atom keys are expected in fresh staged maps, but string keys are handled defensively. Arbitrary named textarea params are expected to reach this `phx-submit` handler without extra wiring; the UI test proves it. The follow-up direct `subscribe/2` edit path is supported by code inspection but needs the preservation/tick tests above before release.

No blocking core API question remains for v1. Product follow-ups are whether to prioritize the lossless editor or a preview, and whether the proposed input limits need adjustment from real usage.
