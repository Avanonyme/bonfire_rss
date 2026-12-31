defmodule Bonfire.Rss.Web.RssMyFeedsButtonLive do
  @moduledoc """
  The header button that links to the page listing the feeds the person signed in keeps in sync (the "Kept in sync" list of `/settings/user/import`), shown beside the `:rss` feed's other buttons by the feed preset (`assigns: page_header_aside:`): that list is otherwise only reachable from the settings pages.
  """
  use Bonfire.UI.Common.Web, :stateless_component

  prop(id, :string, default: nil)

  @doc "Renders the link to the person's kept feeds."
  def render(assigns) do
    assigns
    |> assign(label: l("My feeds"))
    |> render_sface()
  end
end
