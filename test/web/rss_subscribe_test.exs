defmodule Bonfire.Rss.Web.SubscribeTest do
  @moduledoc """
  Subscribing to a feed from the `:rss` feed's header (`Bonfire.Rss.Web.RssSubscribeButtonLive` and `Bonfire.Rss.LiveHandler`): the button opens a form, an address that is not a feed is refused with its reason, and a feed's address is staged, kept and imported (by the background import job).
  """
  use Bonfire.Rss.ConnCase, async: false

  import Ecto.Query

  alias Bonfire.Rss.Bot
  alias Bonfire.Social.Import.Subscriptions

  @fixtures Path.expand("../fixtures", __DIR__)
  @rss_path Path.join(@fixtures, "feed_rss.xml")
  @link "https://feeds.example.local/rss.xml"

  # Scope the selector to this modal because the feed header contains other modal buttons.
  @open_button "#Bonfire-UI-Common-OpenModalLive_Bonfire-Rss-Web-RssSubscribeButtonLive button"
  @form "form[phx-submit='Bonfire.Rss:subscribe']"

  # Other addresses return 404 so tests cannot accidentally fetch unrelated content.
  defp serve(body, content_type) do
    Tesla.Mock.mock(fn
      %{url: @link} ->
        %Tesla.Env{status: 200, headers: [{"content-type", content_type}], body: body}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp submit(view, link) do
    view
    |> element(@open_button)
    |> render_click()

    view
    |> form(@form, %{"link" => link})
    |> render_submit()
  end

  # Feed content arrives asynchronously after mount, so assertions must wait for it.
  defp wait_for(view, text, tries \\ 50) do
    html = render(view)

    cond do
      String.contains?(html, text) ->
        html

      tries > 0 ->
        Process.sleep(100)
        wait_for(view, text, tries - 1)

      true ->
        flunk("the feed never listed #{inspect(text)}")
    end
  end

  setup do
    account = fake_account!()
    me = fake_user!(account)
    {:ok, me: me, account: account, conn: conn(user: me, account: account)}
  end

  test "the :rss feed's header offers the subscribe button beside the feed's info button", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, "/feed/rss")

    assert html =~ "External feeds"
    assert html =~ "Add an RSS feed"
    assert html =~ "About this feed"
    assert has_element?(view, @open_button)
    # a link to the kept feeds, which are otherwise only reachable from the settings pages
    assert has_element?(view, "a[data-role=rss_my_feeds][href='/settings/user/import']")
  end

  test "the bot option in the form publishes the feed's posts as the bot, not as the person", %{
    conn: conn,
    me: me
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    view |> element(@open_button) |> render_click()

    assert view |> form(@form, %{"link" => @link, "as_bot" => "true"}) |> render_submit() =~
             "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

    # Persisting authorship keeps later syncs consistent with the initial import.
    sub = Subscriptions.get_by_link(me, @link)
    assert [%{"source" => "rss", "options" => %{"as_bot" => true}}] = Subscriptions.sources(sub)

    assert bot = Bot.user()
    assert bot.id != me.id

    assert [peered] =
             Bonfire.Federate.ActivityPub.Peered.list_by_canonical_uris([
               "https://blog.example.local/script-dependencies"
             ])

    creator_id =
      Bonfire.Common.Repo.one(
        from(c in Bonfire.Data.Social.Created, where: c.id == ^peered.id, select: c.creator_id)
      )

    assert creator_id == bot.id
  end

  test "an address that is not a feed is refused with its reason, and nothing is kept", %{
    conn: conn,
    me: me
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    html = submit(view, "https://pages.example.local/page")

    assert html =~ "This feed could not be fetched"
    assert Subscriptions.list(me) == []
  end

  test "a feed's address is kept as the person's subscription, and its entries show in the :rss feed",
       %{
         conn: conn,
         me: me
       } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    assert submit(view, @link) =~ "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

    assert sub = Subscriptions.get_by_link(me, @link)
    assert Subscriptions.data(sub)["link"] == @link

    {:ok, view2, _html} = live(conn, "/feed/rss")
    html = wait_for(view2, "Kept by its guid")
    assert html =~ "Kept by its guid"
  end
end
