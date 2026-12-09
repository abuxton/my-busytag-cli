# TagBar: a better Busy Tag app for macOS

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Swift 5.10](https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white)
![License: MIT](https://img.shields.io/badge/license-MIT-blue)

TagBar is a small menu bar app (plus a `tag` command) that drives a [Busy Tag](https://www.busytag.com) over USB
without the vendor app.

<p align="center">
  <img src="assets/Screenshot-final-ui.png" alt="The TagBar panel: status buttons, a text box, colour swatches, brightness, pictures on the tag with thumbnails, the focus timer and automation settings" width="468">
</p>

With it you can:

- **Set your status in one click.** Free, Busy, Focus, On a call, Away, Lunch, Gone home and Off each have a colour and a card.
- **Put your own words on the tag.** Type `🍕 Pizza's here` and the leading emoji becomes the big symbol.
- **Pick an LED colour** from twelve swatches. It also sets the card background. A slider sets screen brightness.
- **Show any picture.** Drop it on the panel or choose it. JPEG, PNG and HEIC are cropped to the 240 × 280 screen;
  animated GIFs stay animated, scaled to fit when they're 1 MB or less.
- **Manage what's on the tag:** see its pictures, show, rename or delete one, or copy a picture over and name it first.
  Pictures keep their own names (`Holiday.JPG` is stored as `Holiday.png`, since it's converted). The only change
  is that commas, which the tag can't take, become spaces.
- **Go red automatically:**
  - during **calendar meetings**, from any calendar macOS knows about (iCloud, Google, Exchange), with an amber
    "Meeting in 4 min" warning first;
  - when your **microphone or camera is in use**, whatever the app (Zoom, Meet, Teams, FaceTime…).
- **Run a focus timer** (15, 25 or 50 minutes) with a progress ring on the tag and a 5-minute break after.
- **Get alerts** from scripts, Shortcuts, CI or Claude Code hooks. They flash the LEDs and show a message for a few seconds.

## Install

### With Homebrew (this repo is its own tap)

```bash
brew tap abuxton/my-busytag-cli https://github.com/abuxton/my-busytag-cli
brew trust abuxton/my-busytag-cli   # newer Homebrew asks you to trust third-party taps
brew install tagbar
brew services start tagbar        # run TagBar now and at login
```

Homebrew builds TagBar from source on your Mac, so macOS doesn't warn that it comes from an unidentified developer.
This installs `TagBar.app` and the `tag` command. To keep the app with your others, run
`ln -sf "$(brew --prefix tagbar)/TagBar.app" ~/Applications/`. To upgrade, run `brew update && brew upgrade tagbar`.

### Prebuilt app

Download `TagBar.app.zip` from the [latest release](https://github.com/abuxton/my-busytag-cli/releases/latest)
and unzip it into `~/Applications`. The app isn't notarised, so the first time, right-click it and choose **Open**.

### From source

```bash
./scripts/build-app.sh --install     # builds TagBar.app into ~/Applications and starts it
ln -s "$PWD/bin/tag" /opt/homebrew/bin/tag   # optional: the command line helper
```

Opening TagBar shows its panel in a window; after that it lives in the menu bar (a tag icon). Opening it again
brings the window back. If you can't see the icon, it's hidden by the notch or by macOS: check
**System Settings › Menu Bar** and allow TagBar. TagBar works fine with the icon hidden; just open the app.

You need Xcode or the Command Line Tools (Swift 5.10+) and macOS 14 or later. **Quit the vendor
Busy Tag app first**: only one program can use the tag's serial port.

### Google Calendar

TagBar reads calendars through macOS (EventKit), so no Google sign-in is needed. Add your Google account under
**System Settings › Internet Accounts › Google** and turn on **Calendars**. Allow TagBar when it asks for calendar
access. If you said no earlier, change it in **Privacy & Security › Calendars**.

Meetings marked *free*, all-day events and invitations you've declined are ignored. Turn on **Show meeting titles**
only if you're happy for passers-by to read them.

## Who wins

When several things want the tag at once, the highest one on this list shows:

1. **Alerts**, which last a few seconds.
2. **Automatic states**: a call, a meeting, or a meeting about to start.
3. **The focus timer.**
4. **Your own status.**

If you pick a status yourself while a call or meeting is showing, your choice stays until that call or meeting ends.
Then automatic switching takes over again. **Resume auto** in the panel does the same immediately.

## The `tag` command and the local API

TagBar listens on `http://127.0.0.1:8737`, on this Mac only. It refuses requests from web pages: any request with an
`Origin` header is rejected.

```bash
tag busy                                   # or free, focus, call, away, lunch, home, off
tag say "Deploying 🚀" --color 22C55E --sub "back at 3"
tag notify "Build finished" --emoji ✅ --color 16A34A --seconds 20
tag color FF8800
tag bright 60
tag image ~/Pictures/party-parrot.gif      # stored as "party-parrot.gif"
tag image ~/Pictures/IMG_0042.HEIC --name "Office cat"
tag rename "Office cat.png" "Desk cat"     # the extension is kept
tag rm "Desk cat.png"
tag show def.png                           # a picture already on the tag
tag timer 25 | tag timer stop
tag clear                                  # drop alerts and your override; let automatic states back in
tag files | tag state
```

Every command is a plain GET or POST. Parameters can be sent in the query string, as a form, or as JSON:

| Path | Parameters |
|:--|:--|
| `/status` | `preset=free\|busy\|focus\|call\|away\|lunch\|home\|off`, or `text`, `color`, `emoji`, `sub` |
| `/notify` | `text` (required), `sub`, `color`, `emoji`, `seconds` |
| `/color` | `hex` |
| `/brightness` | `level` (1–100) |
| `/image` | `path` (a file on this Mac, copied and shown; optional `name`) or `file` (a name on the tag) |
| `/rename` | `from`, `to` |
| `/delete` | `file` |
| `/timer` | `minutes`, or `stop=1` |
| `/clear`, `/state`, `/files` | none |

### Ideas

- **Shortcuts / Focus modes:** make a Shortcuts automation that runs *Get contents of URL*
  `http://127.0.0.1:8737/status?preset=focus` when a Focus turns on, and `preset=free` when it turns off.
- **Claude Code:** add a `Stop` hook running `tag notify "Claude is done" --emoji 🤖`, so the tag flashes when a
  long task finishes.
- **CI / long builds:** `make && tag notify "Build ok" --emoji ✅ || tag notify "Build failed" --color DC2626 --emoji 💥`.

## How it talks to the tag

The tag is a USB CDC serial device that speaks AT commands, documented in
[busy-tag.github.io](https://busy-tag.github.io/hardware). What the app does on each kind of tag:

- **Status cards** are drawn on the Mac. The tag can't render text itself.
- **Uploads use content-hashed file names** (`tbXXXXXX.png`), so going back to a card you've used before is instant.
  Only the 16 most recent are kept on the tag.
- **Firmware 2.x and 3.x** have no drive. Pictures go over serial with `AT+UF`: about 0.4 s for a card and
  6.5 s for a 170 KB picture.
- **Firmware 1.x** (original Busy Tag, 2024) also mounts as a USB drive. Large serial uploads freeze it until you
  replug it. TagBar has a best-effort mode for it that writes pictures through the drive, the way the vendor app does.
  **Update to firmware 2.x instead** (below).

### Updating an original Busy Tag from 1.x to 2.x

Back up first: the update erases what's stored on the tag.

1. **Enter boot mode.** Unplug the tag, hold **BOOT/RESET**, plug it in and let go. The screen stays dark.
2. **Back up the whole flash** (8 MB), then check the copy against the chip:
   ```bash
   uvx esptool --chip esp32s3 --port /dev/cu.usbmodem101 --before no-reset --after no-reset read-flash 0 0x800000 backup.bin
   uvx esptool --chip esp32s3 --port /dev/cu.usbmodem101 --before no-reset --after no-reset verify-flash 0 backup.bin
   ```
3. **Flash 2.x:** `busytag-cli recover /dev/cu.usbmodem101`. It erases the chip and writes the firmware.
4. **Replug normally.** The tag starts on firmware 2.0.

To go back to 1.x, write the backup in boot mode with `write-flash 0 backup.bin`.

## Development

```bash
swift build && swift test
```

| Path | What's there |
|:--|:--|
| `Sources/TagCore` | The protocol, device sync, card rendering and status priority rules. Unit tested. |
| `Sources/TagBar` | The menu bar UI, calendar and call detection, and the local HTTP API. |
