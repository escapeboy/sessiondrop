cask "sessiondrop" do
  version "0.2.1"
  sha256 "74590a666c658904bd82a5a55808dbab12b97318b45077e6b92ff62fed9dd12b"

  url "https://github.com/escapeboy/sessiondrop/releases/download/v#{version}/SessionDrop-#{version}.dmg"
  name "SessionDrop"
  desc "Drop files and text into running Claude Code sessions on other machines"
  homepage "https://github.com/escapeboy/sessiondrop"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  app "SessionDrop.app"

  zap trash: [
    "~/Library/Application Support/SessionDrop",
    "~/Library/Caches/SessionDrop",
    "~/Library/Caches/net.fleetq.sessiondrop",
    "~/Library/HTTPStorages/net.fleetq.sessiondrop",
    "~/Library/Preferences/net.fleetq.sessiondrop.plist",
  ]
end
