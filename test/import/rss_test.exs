defmodule Bonfire.Rss.ImportTest do
  @moduledoc """
  The RSS and Atom import source (`Bonfire.Rss.Import`): what it reads from a feed, what it refuses, and importing a feed kept from its link as the person's subscription.
  """
  use Bonfire.Rss.DataCase, async: false

  import Bonfire.UI.Common.Testing.Helpers

  alias Bonfire.Common.Import
  alias Bonfire.Common.Repo
  alias Bonfire.Data.Identity.Named
  alias Bonfire.Data.Social.Created
  alias Bonfire.Data.Social.PostContent
  alias Bonfire.Federate.ActivityPub.Peered
  alias Bonfire.Rss.Bot
  alias Bonfire.Rss.Import, as: RssImport
  alias Bonfire.Social.Import.Subscriptions
  alias Bonfire.Tag.Tagged

  @fixtures Path.expand("../fixtures", __DIR__)
  @rss_path Path.join(@fixtures, "feed_rss.xml")
  @atom_path Path.join(@fixtures, "feed_atom.xml")
  @page_path Path.join(@fixtures, "page.html")

  @link "https://feeds.example.local/rss.xml"

  @entry_urls [
    "https://blog.example.local/script-dependencies",
    "https://blog.example.local/email-dependencies",
    "https://blog.example.local/kept-by-guid"
  ]

  # Other addresses return 404 so tests cannot accidentally fetch unrelated content.
  defp serve(body, content_type) do
    Tesla.Mock.mock(fn
      %{url: @link} ->
        %Tesla.Env{status: 200, headers: [{"content-type", content_type}], body: body}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp staged!(path) do
    assert {:ok, staged} = RssImport.stage(path)
    on_exit(fn -> File.rm_rf(staged.dir) end)
    staged
  end

  defp read_term(dir, name) do
    dir |> Path.join(name) |> File.read!() |> :erlang.binary_to_term([:safe])
  end

  defp index(staged), do: read_term(staged.dir, "items_index.term")
  defp item(staged, n), do: read_term(staged.dir, "items/#{n}.term")

  defp count_tagged_rss do
    Repo.one(
      from(t in Tagged,
        join: n in Named,
        on: n.id == t.tag_id,
        where: n.name == "rss",
        select: count(t.id)
      )
    )
  end

  describe "staging a feed file" do
    test "an RSS feed is staged as one item per entry, under the channel's title" do
      staged = staged!(@rss_path)

      assert staged.source == RssImport
      assert staged.name == "Example & Co feed"
      assert [%{key: :items, count: 3, importable?: true}] = staged.items

      assert [%{reason: reason}] = staged.summary
      assert reason =~ "skipped"

      assert [%{n: 1, url: url1}, %{n: 2, url: url2}, %{n: 3, url: url3}] = index(staged)
      assert [url1, url2, url3] == @entry_urls
    end

    test "an entry's title and author are read as plain text, its body as markup, and its date as a date" do
      entry = item(staged!(@rss_path), 1)

      # Floki's CDATA handling must not cause entities to be decoded twice.
      assert entry.title == "Script Dependencies & Third Parties"
      assert entry.author == "Jo Writer"

      # Preserve markup until the sanitiser runs during publication.
      assert entry.summary =~ "<p>"
      assert entry.summary =~ "Some summary text"
      assert entry.html =~ ~s(<a href="https://blog.example.local/one">a link in it</a>)
      assert entry.published_at == ~U[2024-01-16 09:30:00Z]
    end

    test "an entry's date is read in the zone it names, and falls back to no date" do
      staged = staged!(@rss_path)

      # 12:00 EST is 17:00 UTC
      assert item(staged, 2).published_at == ~U[2024-01-17 17:00:00Z]
      assert item(staged, 3).published_at == nil
    end

    test "an entry without a link keeps its guid when that is a link, and its description as its body" do
      staged = staged!(@rss_path)

      entry = item(staged, 2)
      assert entry.title == "Email Dependencies & Alerts"
      assert entry.html == entry.summary

      assert item(staged, 3).url == "https://blog.example.local/kept-by-guid"
    end

    test "an Atom feed's entries are read from their alternate link, author name and ISO 8601 date" do
      staged = staged!(@atom_path)

      assert staged.name == "Example Atom feed"
      assert [%{key: :items, count: 2, importable?: true}] = staged.items

      entry = item(staged, 1)
      # the alternate link, not the feed's self link
      assert entry.url == "https://blog.example.local/atom-one"
      assert entry.title == "Atom entry & link"
      assert entry.author == "Ann Atom"
      # 10:00+01:00 is 09:00 UTC
      assert entry.published_at == ~U[2024-02-01 09:00:00Z]
      assert entry.html =~ "The body of the atom entry."

      later = item(staged, 2)
      assert later.url == "https://blog.example.local/atom-two"
      assert later.title == "Second atom entry"
      assert later.published_at == ~U[2024-02-02 12:00:00Z]
      # no content, so the summary is the body
      assert later.html == later.summary
    end

    test "a document that is not a feed is refused" do
      assert {:error, message} = RssImport.stage(@page_path)
      assert message =~ "not an RSS or Atom feed"
    end

    test "a link that is not an http(s) address is refused" do
      assert {:error, message} = RssImport.stage_link("not a link")
      assert message =~ "not a link to an RSS or Atom feed"
    end
  end

  describe "claiming a pasted link" do
    test "an answer that is itself a feed claims its link outright" do
      assert RssImport.detect_link(@link, content_type: "application/rss+xml") == [{100, @link}]
      assert RssImport.detect_link(@link, content_type: "application/atom+xml") == [{100, @link}]
    end

    test "a page offers the feeds it declares, and nothing else" do
      other = "https://blog.example.local/atom.xml"

      unfurled = %{
        content_type: "text/html",
        feeds: [
          %{type: "application/rss+xml", href: @link},
          %{type: "application/atom+xml", href: other},
          %{type: "text/html", href: "https://blog.example.local/"}
        ]
      }

      assert RssImport.detect_link("https://blog.example.local/", unfurled) == [
               {90, @link},
               {90, other}
             ]
    end

    test "a page with no feeds claims nothing" do
      assert RssImport.detect_link("https://blog.example.local/", content_type: "text/html") ==
               []
    end
  end

  describe "materializing a staged feed" do
    test "one job is made per entry, named by the entry's link" do
      staged = staged!(@rss_path)

      assert {:ok, %{jobs: jobs, skipped: []}} = RssImport.materialize(staged, [:items], [])

      assert Enum.all?(jobs, &(&1.op == "rss_post_import"))
      assert Enum.all?(jobs, &(&1.key == :items))
      assert Enum.map(jobs, & &1.identifiers) == Enum.map(@entry_urls, &[&1])
      assert Enum.map(jobs, & &1.args["n"]) == [1, 2, 3]
      assert Enum.all?(jobs, &(&1.args["dir"] == staged.dir))
      refute Enum.any?(jobs, &Map.has_key?(&1.args, "as_bot"))
    end

    test "the item offers to publish as a bot, and ticking it makes each job say so" do
      staged = staged!(@rss_path)

      assert [%{options: [%{key: :as_bot, default: false}]}] = staged.items

      assert {:ok, %{jobs: jobs}} = RssImport.materialize(staged, [:items], as_bot: true)
      assert Enum.all?(jobs, &(&1.args["as_bot"] == true))
    end
  end

  describe "importing a feed kept from its link" do
    test "its entries are published as #rss posts, and the link is kept as the person's subscription" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()

      assert {:ok, staged} = Import.stage_link_or_detect(@link, :rss)
      on_exit(fn -> File.rm_rf(staged.dir) end)

      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      # The default 1440-minute interval makes kept subscriptions refresh daily.
      assert sub = Subscriptions.get_by_link(me, @link)
      data = Subscriptions.data(sub)
      assert data["link"] == @link
      assert data["source"] == "rss"
      assert data["keys"] == ["items"]
      assert data["interval"] == 1440

      # Canonical URLs preserve each entry's provenance and prevent duplicate imports.
      posts = Peered.list_by_canonical_uris(@entry_urls)
      assert Enum.map(posts, & &1.canonical_uri) |> Enum.sort() == Enum.sort(@entry_urls)

      first =
        Enum.find(posts, &(&1.canonical_uri == "https://blog.example.local/script-dependencies"))

      content = Repo.get!(PostContent, first.id)
      # Sanitising escapes stored titles, so verify both stored HTML and the text readers see.
      assert content.name == "Script Dependencies &amp; Third Parties"
      assert HtmlEntities.decode(content.name) == "Script Dependencies & Third Parties"
      assert content.html_body =~ "The body of the first post"
      assert content.html_body =~ ~s(href="https://blog.example.local/script-dependencies")
      assert content.html_body =~ "Read the full article"
      # `#rss` is what makes the post show in the `:rss` feed
      assert content.html_body =~ "#rss"
      assert count_tagged_rss() == 3

      # an ordinary post of the same author is not in the `:rss` feed
      assert {:ok, _} =
               Bonfire.Posts.publish(
                 current_user: me,
                 post_attrs: %{post_content: %{html_body: "<p>Not imported</p>"}},
                 boundary: "public"
               )

      %{edges: edges} =
        Bonfire.Social.FeedLoader.feed(:rss, current_user: me, paginate: [limit: 10])

      assert length(edges) == 3

      # staging the same feed again leaves out what came in the first time
      assert {:ok, staged_again} = Import.stage_link_or_detect(@link, :rss)
      on_exit(fn -> File.rm_rf(staged_again.dir) end)

      assert {:ok, %{jobs: [], skipped: [%{reason: reason}]}} =
               RssImport.materialize(staged_again, [:items], [])

      assert reason =~ "3"
    end

    test "with the :as_bot option ticked, its entries are published by the RSS bot, and the choice is kept" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()

      assert {:ok, staged} = Import.stage_link_or_detect(@link, :rss)
      on_exit(fn -> File.rm_rf(staged.dir) end)

      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing", "as_bot"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      assert bot = Bot.user()
      assert bot.id != me.id

      # Persisting authorship keeps later syncs consistent with the initial import.
      sub = Subscriptions.get_by_link(me, @link)
      assert [%{"source" => "rss", "options" => %{"as_bot" => true}}] = Subscriptions.sources(sub)

      posts = Peered.list_by_canonical_uris(@entry_urls)
      assert length(posts) == 3

      authors =
        Enum.map(posts, fn post ->
          Repo.one(from(c in Created, where: c.id == ^post.id, select: c.creator_id))
        end)

      assert Enum.uniq(authors) == [bot.id]

      assert count_tagged_rss() == 3
    end
  end
end
