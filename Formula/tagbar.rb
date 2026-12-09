class Tagbar < Formula
  desc "Menu bar app and CLI for the Busy Tag: status, words, pictures, calendar and calls"
  homepage "https://github.com/abuxton/my-busytag-cli"
  url "https://github.com/abuxton/my-busytag-cli/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "73a2b861e8d56d59dada7e02e946ea3947d2962f8ee16c20dacfa1035f375edc"
  license "MIT"
  head "https://github.com/abuxton/my-busytag-cli.git", branch: "main"

  depends_on xcode: ["15.3", :build]
  depends_on macos: :sonoma
  depends_on arch: :arm64

  conflicts_with "tag", because: "both install a `tag` command"

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release", "--product", "TagBar"
    app = prefix/"TagBar.app/Contents"
    (app/"MacOS").install ".build/release/TagBar"
    app.install "Support/Info.plist"
    system "codesign", "--force", "--sign", "-", "--identifier", "io.github.abuxton.tagbar", prefix/"TagBar.app"
    bin.install "bin/tag"
  end

  service do
    run [opt_prefix/"TagBar.app/Contents/MacOS/TagBar"]
    keep_alive successful_exit: false
    process_type :interactive
  end

  def caveats
    <<~EOS
      TagBar.app was installed to:
        #{opt_prefix}/TagBar.app

      Start it now and at login:
        brew services start tagbar
      Or put it with your other apps and open it from there:
        ln -sf #{opt_prefix}/TagBar.app ~/Applications/TagBar.app

      Quit the vendor Busy Tag app first: only one program can use the tag.
      The `tag` command talks to the running app (try `tag help`).
    EOS
  end

  test do
    assert_match "drive your Busy Tag", shell_output("#{bin}/tag help")
    assert_path_exists prefix/"TagBar.app/Contents/MacOS/TagBar"
    system "codesign", "--verify", prefix/"TagBar.app"
  end
end
