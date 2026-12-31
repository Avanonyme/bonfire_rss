defmodule Bonfire.Rss.Web.RssSubscribeButtonLive do
  @moduledoc """
  The header button that opens the form to subscribe to an RSS or Atom feed, shown beside the feed's info button by the `:rss` feed preset (`assigns: page_header_aside:`).
  """
  use Bonfire.UI.Common.Web, :stateless_component

  prop(id, :string, default: nil)

  @doc "Renders the subscribe button and its form modal."
  def render(assigns) do
    assigns
    |> assign(label: l("Add an RSS feed"))
    |> render_sface()
  end
end
