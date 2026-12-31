defmodule Bonfire.Rss.Bot do
  @moduledoc """
  The service character that posts are published by when a person importing a feed picks not to publish as themselves: one per instance, with no account, that cannot sign in and is not listed.

  Made on first use, the way the federation bot is (`Bonfire.Federate.ActivityPub.AdapterUtils.get_or_create_service_character/0`).
  """
  import Untangle

  alias Bonfire.Me.Users

  # 26 characters, as the other service characters' ids are, and sorting after real ULIDs
  @id "1RSSF33DB0T000000000000000"
  @username "rss_bot"
  @name "RSS bot"
  # plain English and not `l/1`: stored once, in the language of whoever's import made it first
  @bio "Imports public RSS and Atom feeds into posts on behalf of people on this instance."

  @doc "The RSS bot, or nil if it could not be made."
  def user do
    case Users.get_or_create_service_character(@id, @username, @bio, @name) do
      %{id: @id} = user ->
        user

      other ->
        warn(other, "Could not get the RSS bot")
        nil
    end
  end
end
