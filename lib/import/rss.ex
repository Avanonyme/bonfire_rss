defmodule Bonfire.Rss.Import do
  @moduledoc """
  Integrates RSS and Atom feeds with Bonfire's importer, publishing their entries as posts tagged `#rss` so the `:rss` feed preset can list them.

  Entries are staged in separate files (`items/<n>.term`) with an index (`items_index.term`), so materialization and import jobs read only the entries they need.

  Limitations: the feed is read whole into memory; an entry already imported (found by its link) is not imported again, nor updated when the feed changes it; RSS `pubDate` (RFC 822) and Atom `published`/`updated` (ISO 8601) are the only date formats read; a feed that answers a web page's content type is still read as a feed if it parses as one.
  """
  @behaviour Bonfire.Common.ImportModule

  use Bonfire.Common.Localise
  use Bonfire.Common.Repo
  import Bonfire.Common.Utils, only: [maybe_apply: 3, maybe_apply: 4]

  alias Bonfire.Common.Config
  alias Bonfire.Common.Import
  alias Bonfire.Rss.Bot

  @op "rss_post_import"
  @hashtag "rss"
  @feed_types ["application/rss+xml", "application/atom+xml"]

  @months %{
    "jan" => 1,
    "feb" => 2,
    "mar" => 3,
    "apr" => 4,
    "may" => 5,
    "jun" => 6,
    "jul" => 7,
    "aug" => 8,
    "sep" => 9,
    "oct" => 10,
    "nov" => 11,
    "dec" => 12
  }

  @zones %{
    "ut" => "+00:00",
    "gmt" => "+00:00",
    "est" => "-05:00",
    "edt" => "-04:00",
    "cst" => "-06:00",
    "cdt" => "-05:00",
    "mst" => "-07:00",
    "mdt" => "-06:00",
    "pst" => "-08:00",
    "pdt" => "-07:00"
  }

  @impl true
  def import_source, do: :rss

  @impl true
  def import_source_label, do: l("RSS or Atom feed")

  @impl true
  def import_ops, do: [@op]

  @impl true
  def import_op_label(@op), do: l("Feed item")
  def import_op_label(_), do: nil

  @impl true
  def import_op_phrase(@op), do: l("Importing feed item")
  def import_op_phrase(_), do: nil

  @doc """
  Claims a link whose answer is a feed (`application/rss+xml` or `application/atom+xml`, score 100), and a page that links feeds (`<link rel="alternate" type="application/rss+xml">`, 90 each).

  Limitations: a feed served as `text/xml` or `application/xml` is not claimed here (paste it with the type picked instead); only the feeds the page declares in its `<link rel="alternate">` tags are offered.
  """
  @impl true
  def detect_link(link, unfurled) do
    direct_links = if unfurled[:content_type] in @feed_types, do: [{100, link}], else: []

    declared_links =
      for %{type: type, href: href} <- List.wrap(unfurled[:feeds]),
          type in @feed_types,
          is_binary(href),
          href != "",
          do: {90, href}

    Enum.uniq_by(direct_links ++ declared_links, &elem(&1, 1))
  end

  @doc """
  Fetches the feed at `link` and stages it as one item `:items`, one job per entry.

  Limitations: the feed is fetched here, so a slow feed holds up the caller for as long as it takes.
  """
  @impl true
  def stage_link(link, _opts \\ []) when is_binary(link) do
    with {:ok, url} <- feed_url(link),
         {:ok, body} <- fetch(url) do
      stage_body(body)
    end
  end

  @doc """
  Parses the feed file at `path` and stages it as `stage_link/2` does.
  """
  @impl true
  def stage(path) when is_binary(path) do
    with {:ok, body} <- File.read(path), do: stage_body(body)
  end

  @doc """
  One job per staged entry, for the importer: `identifiers` are the entry's link, and each job's `n` says which staged entry it imports. `as_bot: true` in `opts` (the item's `:as_bot` option) makes each job's args carry `"as_bot" => true`, so its post is published by `Bonfire.Rss.Bot` instead of the importer.

  Entries whose link was already imported are left out, and said so in `skipped`.
  """
  @impl true
  def materialize(%{dir: dir}, keys, opts) do
    if :items in keys do
      index = read_index(dir)
      imported_urls = already_imported(index)
      {imported, entries} = Enum.split_with(index, &MapSet.member?(imported_urls, &1[:url]))
      as_bot? = opts[:as_bot] == true

      {:ok,
       %{
         jobs:
           for entry <- entries do
             %{
               key: :items,
               op: @op,
               identifiers: [entry[:url] || entry[:title] || "item #{entry.n}"],
               args: job_args(dir, entry.n, as_bot?)
             }
           end,
         skipped: already_lines(length(imported))
       }}
    else
      {:ok, %{jobs: []}}
    end
  end

  @doc """
  Publishes one staged entry as a post of the importer (`opts[:current_user]`) — or of `Bonfire.Rss.Bot` when the job's args carry `"as_bot" => true` (the item's `:as_bot` option) — with `Bonfire.Posts.publish_imported/3`: backdated to the entry's date, its link kept as where it came from and linked at the end of the body, and `#rss` ending its body so the post is tagged `#rss`.

  Options (from the extension's config): `:sanitise` (see `Bonfire.Common.Text.maybe_sane_html/2`, here `:imported` unless configured) and `:post_into_group` (a group's id; the importer is made a member and allowed to post there, and the post is placed in the group with the group's own boundary).
  """
  @impl true
  def perform_import(@op, identifier, opts) do
    args = opts[:args] || %{}
    dir = args["dir"]

    with true <- Import.staged_dir?(dir) || {:error, :not_a_staged_dir},
         n when is_integer(n) <- args["n"] || {:error, :no_item},
         {:ok, binary} <- File.read(item_path(dir, n)),
         {:ok, author} <- author_for(args, opts) do
      entry = :erlang.binary_to_term(binary, [:safe])

      Bonfire.Posts.publish_imported(
        author,
        %{
          name: entry[:title],
          summary: entry[:summary],
          html_body: post_body(entry[:html], entry[:url]),
          published_at: entry[:published_at],
          canonical_url: entry[:url],
          uploaded_media: []
        },
        publish_opts(author)
      )
      |> case do
        {:ok, post} -> {:ok, post}
        other -> Import.handle_error(@op, identifier, other)
      end
    else
      {:error, _} = e -> e
      other -> error(other, "Could not import this feed item")
    end
  end

  defp author_for(%{"as_bot" => true}, _opts) do
    case Bot.user() do
      nil -> error(:no_bot, l("Could not publish as the bot"))
      bot -> {:ok, bot}
    end
  end

  defp author_for(_args, opts), do: {:ok, opts[:current_user]}

  defp job_args(dir, n, true), do: %{"dir" => dir, "n" => n, "as_bot" => true}
  defp job_args(dir, n, _), do: %{"dir" => dir, "n" => n}

  defp stage_body(body) do
    with {:ok, feed} <- parse(body),
         {:ok, dir} <- Import.make_staging_dir(),
         :ok <- File.mkdir_p(Path.join(dir, "items")) do
      {index, skipped} = stage_entries(feed.entries, dir)
      File.write!(index_path(dir), :erlang.term_to_binary(index))
      Import.enqueue_archive_cleanup(dir)

      {:ok,
       %{
         source: __MODULE__,
         dir: dir,
         items: [
           %{
             key: :items,
             label: l("Feed items"),
             count: length(index),
             importable?: index != [],
             reason: if(index == [], do: l("Nothing to import in it")),
             options: item_options(index)
           }
         ],
         summary: skipped_lines(skipped)
       }
       |> put_name(feed[:title])}
    end
  end

  defp stage_entries(entries, dir) do
    {index, skipped} =
      Enum.reduce(entries, {[], 0}, fn entry, {index, skipped} ->
        if importable?(entry) do
          n = length(index) + 1
          File.write!(item_path(dir, n), :erlang.term_to_binary(Map.put(entry, :n, n)))

          index_entry = entry |> Map.take([:url, :title]) |> Map.put(:n, n)

          {[index_entry | index], skipped}
        else
          {index, skipped + 1}
        end
      end)

    {Enum.reverse(index), skipped}
  end

  defp item_options([]), do: []

  defp item_options(_index),
    do: [%{key: :as_bot, label: l("Publish as a bot instead of you"), default: false}]

  defp put_name(staged, name) when is_binary(name) do
    case String.trim(name) do
      "" -> staged
      name -> Map.put(staged, :name, name)
    end
  end

  defp put_name(staged, _), do: staged

  defp importable?(entry),
    do:
      entry[:url] not in [nil, ""] or entry[:title] not in [nil, ""] or
        entry[:html] not in [nil, ""]

  defp feed_url(link) do
    case URI.parse(String.trim(link)) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) ->
        {:ok, URI.to_string(uri)}

      _ ->
        error(:not_a_link, l("This is not a link to an RSS or Atom feed"))
    end
  end

  defp fetch(url) do
    with {:ok, %{status: 200, body: body}} when is_binary(body) <-
           Bonfire.Common.HTTP.get(url, [{"accept", accept_header()}, {"user-agent", "Bonfire"}],
             follow_redirects: 5
           ) do
      {:ok, body}
    else
      {:ok, %{status: status}} -> error(status, l("This feed could not be fetched"))
      {:error, reason} when is_binary(reason) -> error(reason)
      {:error, reason} -> error(reason, l("This feed could not be fetched"))
    end
  end

  defp accept_header,
    do: Enum.join(@feed_types, ", ") <> ", application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5"

  defp parse(body) when is_binary(body) do
    doc = Floki.parse_document!(body)

    cond do
      Floki.find(doc, "item") != [] ->
        {:ok, %{title: title(doc), entries: entries(doc, "item")}}

      Floki.find(doc, "entry") != [] ->
        {:ok, %{title: title(doc), entries: entries(doc, "entry")}}

      feed_document?(doc) ->
        {:ok, %{title: title(doc), entries: []}}

      true ->
        error(:not_a_feed, l("This is not an RSS or Atom feed"))
    end
  rescue
    e -> error(e, l("This is not an RSS or Atom feed"))
  end

  defp feed_document?(doc) do
    doc
    |> List.wrap()
    |> Enum.any?(fn
      {tag, _attrs, _children} when is_binary(tag) -> tag in ["rss", "feed", "rdf:rdf"]
      _ -> false
    end)
  end

  defp title(doc) when is_list(doc) do
    plain_text(doc, ["channel > title", "feed > title"])
  end

  defp entries(doc, selector),
    do: doc |> Floki.find(selector) |> Enum.map(&entry(&1, selector))

  defp entry(node, "item") do
    %{
      title: plain_text(node, ["title"]),
      url: entry_url(first_text(node, ["link"]), first_text(node, ["guid"])),
      html: first_text(node, ["content|encoded", "description"]),
      summary: first_text(node, ["description"]),
      published_at: published_at(node, ["pubdate", "published", "updated"]),
      author: plain_text(node, ["dc|creator", "author"])
    }
  end

  defp entry(node, "entry") do
    %{
      title: plain_text(node, ["title"]),
      url: atom_url(node),
      html: first_text(node, ["content", "summary"]),
      summary: first_text(node, ["summary"]),
      published_at: published_at(node, ["published", "updated"]),
      author: plain_text(node, ["author > name", "author"])
    }
  end

  # A non-URL GUID identifies an entry but cannot locate its source page.
  defp entry_url(link, _guid) when is_binary(link) and link != "", do: link

  defp entry_url(_link, guid) when is_binary(guid) do
    if String.starts_with?(guid, ["http://", "https://"]), do: guid
  end

  defp entry_url(_link, _guid), do: nil

  # Atom defines an omitted `rel` as `alternate`; other relations may not lead to the entry.
  defp atom_url(node) do
    node
    |> Floki.find("link")
    |> Enum.find_value(fn link ->
      href = link |> Floki.attribute("href") |> List.first()
      rel = link |> Floki.attribute("rel") |> List.first()

      if is_binary(href) and href != "" and rel in [nil, "", "alternate"], do: href
    end)
  end

  # Decode plain-text fields here because publishing escapes them again, which would turn `&amp;` into `&amp;amp;`.
  defp plain_text(node, selectors) do
    case first_text(node, selectors) do
      nil -> nil
      text -> HtmlEntities.decode(text)
    end
  end

  defp first_text(node, selectors) do
    Enum.find_value(selectors, fn selector ->
      case node |> Floki.find(selector) |> Floki.text() do
        "" -> nil
        text -> text |> unmarshal_cdata() |> String.trim() |> non_empty()
      end
    end)
  end

  # Floki preserves CDATA markers around plain text but not markup; strip them so titles are not published with markers.
  defp unmarshal_cdata(text) do
    text
    |> String.replace_prefix("<![CDATA[", "")
    |> String.replace_suffix("]]>", "")
  end

  defp non_empty(""), do: nil
  defp non_empty(text), do: text

  defp published_at(node, selectors) do
    node
    |> first_text(selectors)
    |> parse_date()
  end

  defp parse_date(nil), do: nil

  defp parse_date(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> if text =~ ~r/^\d{4}-\d{2}-\d{2}/, do: iso_date(text), else: rfc822_date(text)
    end
  end

  defp parse_date(_), do: nil

  defp iso_date(text), do: Bonfire.Common.DatesTimes.to_date_time(text)

  # RFC 822 permits named zones and optional seconds, so normalize it before using the ISO 8601 date parser.
  defp rfc822_date(text) do
    with [_, day, month, year, hour, minute, second, zone] <-
           Regex.run(
             ~r/^(?:\w{3},\s*)?(\d{1,2})\s+(\w{3})\s+(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s+([+-]\d{4}|[A-Za-z]{1,5})?/,
             text
           ),
         month when is_integer(month) <- @months[String.downcase(month)],
         iso =
           "#{year}-#{pad(month)}-#{pad(String.to_integer(day))}T#{pad(String.to_integer(hour))}:#{minute}:#{or_default(second, "00")}#{iso_offset(zone)}" do
      iso_date(iso)
    else
      _ -> nil
    end
  end

  defp or_default(value, _default) when is_binary(value) and value != "", do: value
  defp or_default(_value, default), do: default

  defp iso_offset(zone) do
    case zone do
      <<sign::binary-size(1), _::binary>> = offset
      when sign in ["+", "-"] and byte_size(offset) == 5 ->
        String.slice(offset, 0, 3) <> ":" <> String.slice(offset, 3, 2)

      zone when is_binary(zone) ->
        @zones[String.downcase(zone)] || "Z"

      _ ->
        "Z"
    end
  end

  defp pad(n) when is_integer(n) and n < 10, do: "0#{n}"
  defp pad(n), do: to_string(n)

  defp read_index(dir) do
    case File.read(index_path(dir)) do
      {:ok, binary} -> :erlang.binary_to_term(binary, [:safe])
      _ -> []
    end
  end

  defp index_path(dir), do: Path.join(dir, "items_index.term")
  defp item_path(dir, n) when is_integer(n), do: Path.join([dir, "items", "#{n}.term"])

  # `publish_imported/3` stores entry links as canonical URIs, so matching them prevents duplicate imports.
  defp already_imported(index) do
    urls = for %{url: url} <- index, is_binary(url), do: url

    case maybe_apply(Bonfire.Federate.ActivityPub.Peered, :list_by_canonical_uris, [urls],
           fallback_return: []
         ) do
      list when is_list(list) -> MapSet.new(list, & &1.canonical_uri)
      _ -> MapSet.new()
    end
  end

  defp already_lines(0), do: []

  defp already_lines(count),
    do: [
      %{
        key: l("Feed items"),
        reason: lp("%{count} already imported", "%{count} already imported", count, count: count)
      }
    ]

  defp skipped_lines(0), do: []

  defp skipped_lines(count),
    do: [
      %{
        key: l("Feed items"),
        reason:
          lp("%{count} skipped, nothing to import", "%{count} skipped, nothing to import", count,
            count: count
          )
      }
    ]

  defp post_body(html, url) do
    [html, source_link(url), "<p>" <> "#" <> @hashtag <> "</p>"]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n")
  end

  defp source_link(url) when is_binary(url) and url != "",
    do:
      ~s(<p><a href=") <>
        HtmlEntities.encode(url) <>
        ~s(" target="_blank" rel="noopener noreferrer">) <>
        l("Read the full article") <> "</a></p>"

  defp source_link(_), do: nil

  defp publish_opts(author) do
    context = group_context()

    context_opts =
      case context do
        nil ->
          []

        context ->
          maybe_apply(Bonfire.Classify.Routing, :ensure_author_can_post, [author, context, nil])

          boundary =
            maybe_apply(Bonfire.Classify.Routing, :default_boundary, [context],
              fallback_return: "public"
            )

          place_opts =
            List.wrap(
              maybe_apply(Bonfire.Classify.Routing, :publish_opts, [context], fallback_return: [])
            )

          Keyword.put([boundary: boundary] ++ place_opts, :boundary, boundary)
      end

    Keyword.put(context_opts, :sanitise, sanitise())
  end

  defp group_context do
    case Config.get([:bonfire_rss, :post_into_group], nil) do
      group_id when is_binary(group_id) and group_id != "" ->
        case maybe_apply(Bonfire.Classify.Routing, :resolve_context, [group_id, nil],
               fallback_return: {:no_context, nil}
             ) do
          {:no_context, _} -> nil
          {_kind, context} -> context
        end

      _ ->
        nil
    end
  end

  defp sanitise do
    case Config.get([:bonfire_rss, :sanitise], :imported) do
      kind when kind in [:imported, :page, :unsafe, :strict] -> kind
      _ -> :imported
    end
  end
end
