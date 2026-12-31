# Brew delivers Burn; `burn setup` installs it into ~/Applications and starts it.
# Each release sets the url and checksum: they name the tag, so they can only follow it.
class Burn < Formula
  desc "Gets the most work out of your Claude and Codex plans, and never runs out"
  homepage "https://github.com/shwarmadev/burn-tracker"
  url "https://github.com/shwarmadev/burn-tracker/archive/refs/tags/v0.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"

  depends_on "node" => :build
  depends_on macos: :sequoia

  def install
    ENV["BURN_REVISION"] = "v#{version}"
    ENV["BURN_CHANNEL"] = "brew"
    system "scripts/build-app.sh"
    prefix.install "build/Burn.app"
    # Through opt, so the service finds the next brew upgrade at the same path.
    (bin/"burn").write <<~SH
      #!/bin/bash
      exec "#{opt_prefix}/Burn.app/Contents/MacOS/burn-control" "$@"
    SH
  end

  def caveats
    <<~EOS
      Run `burn setup` to install Burn into ~/Applications and start it, watch-only.
    EOS
  end

  test do
    # The version is App/Info.plist's: a release raises it there, then is tagged.
    assert_equal "Burn #{version}", shell_output("#{bin}/burn version").strip
  end
end
