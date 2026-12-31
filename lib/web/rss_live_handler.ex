defmodule Bonfire.Rss.LiveHandler do
  @moduledoc """
  Handles the `:rss` feed header's subscribe form (`Bonfire.Rss.Web.RssSubscribeButtonLive`): stages the pasted feed with `Bonfire.Rss.Import` and queues its entries for import, kept up to date as a subscription of the person signed in.

  The event is namespaced (`"Bonfire.Rss:subscribe"`), which is what lets it pass the guest guard of `Bonfire.UI.Common.LiveHandlers`, so the person signed in is required here.
  """
  use Bonfire.UI.Common.Web, :live_handler

  alias Bonfire.Common.Import

  def handle_event("subscribe", %{"link" => link} = params, socket) do
    with %{} = user <- current_user_required!(socket),
         link when is_binary(link) <- String.trim(link || ""),
         true <- link != "" || {:error, l("Please paste the address of a feed")},
         {:ok, staged} <- Import.stage_link_or_detect(link, :rss),
         {:ok, _job} <-
           Import.queue_import(user, staged, [:items], ticked_keys(params), %{}, []) do
      Bonfire.UI.Common.OpenModalLive.close()

      {:noreply,
       assign_flash(
         socket,
         :info,
         l("Fetching that feed, its posts will appear here shortly")
       )}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign_flash(socket, :error, message)}

      other ->
        warn(other, "Could not subscribe to an RSS feed")

        {:noreply, assign_flash(socket, :error, l("Could not subscribe to that feed"))}
    end
  end

  # Subscriptions always sync the feed; only bot authorship is opt-in.
  defp ticked_keys(params) do
    ["keep_importing"] ++ if(params["as_bot"] == "true", do: ["as_bot"], else: [])
  end
end
