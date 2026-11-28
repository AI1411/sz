# version と sha256 は .github/workflows/release.yml がリリース時に成果物へ合わせる。
# バージョンの正は build.zig.zon の .version。タグがそれと違うリリースは失敗する。
class Sz < Formula
  desc "Fast directory size visualizer with TUI mode"
  homepage "https://github.com/AI1411/sz"
  version "0.1.2"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/AI1411/sz/releases/download/v#{version}/sz-macos-arm64.tar.gz"
      sha256 "7a11d83485bb34a533e02510b9615175b3e7a1a32887ad21ffd91a72a93782b7"
    end
    on_intel do
      url "https://github.com/AI1411/sz/releases/download/v#{version}/sz-macos-x86_64.tar.gz"
      sha256 "1007e1182d25f121d0a1c15d8ab1aed992628f4989e201e5d16a8429d02d30d4"
    end
  end

  def install
    bin.install "sz"
  end

  test do
    assert_match "sz #{version}", shell_output("#{bin}/sz --version")
  end
end
