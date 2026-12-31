defmodule Bonfire.Rss do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  use Bonfire.Common.Config
  use Bonfire.Common.Localise
  import Bonfire.Common.Modularity.DeclareHelpers

  declare_extension(
    l("RSS"),
    icon: "ph:rss",
    description: l("Import posts from external RSS and Atom feeds"),
    default_nav: [
      Bonfire.UI.Social.FeedsLive
    ]
  )

  @doc "Uses Bonfire's shared repository rather than configuring a separate one for this extension."
  def repo, do: Config.repo()
end
