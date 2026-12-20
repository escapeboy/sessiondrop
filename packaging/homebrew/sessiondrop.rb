cask "sessiondrop" do
  version "0.2.0"
  sha256 "969ef0c6130651148f6d702915ba2149a1efaff9558eb09346c4cfba2132d5da"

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
