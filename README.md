# VidCopy.spoon

A [Hammerspoon](https://www.hammerspoon.org) Spoon that copies videos from your Android phone to your Mac when you plug it in, sorted into a folder per day. A small box in the corner of the screen shows progress.

By default it copies videos recorded with the Pixel Camera app and leaves the phone untouched. It can also delete videos from the phone once they're safely copied, and make constant-frame-rate copies for video editors such as Kdenlive.

## Requirements

- macOS with Hammerspoon
- adb: `brew install --cask android-platform-tools`
- **USB debugging** turned on in the phone's developer options
- ffmpeg, only for converting: `brew install ffmpeg`

## Install

1. Clone this repo into your Spoons folder:
   ```sh
   git clone https://github.com/EricNelson12/VidCopy.spoon.git ~/.hammerspoon/Spoons/VidCopy.spoon
   ```
2. Add this to `~/.hammerspoon/init.lua`:
   ```lua
   hs.loadSpoon("VidCopy"):start()
   ```
3. Choose **Reload Config** from the Hammerspoon menu bar icon.
4. Plug in the phone, unlock it and allow USB debugging.

It reacts to Google phones. For another brand, set its USB vendor ID (this one is Samsung), and set `PACKAGES` as described below:

```lua
hs.loadSpoon("VidCopy")
spoon.VidCopy.usbVendorID = 0x04e8
spoon.VidCopy:start()
```

## Settings

```sh
cd ~/.hammerspoon/Spoons/VidCopy.spoon
cp vidcopy.conf.example vidcopy.conf
```

Edit `vidcopy.conf` to choose the destination folder, which camera apps to copy from, and whether to convert. Then check what it would do, with the phone plugged in:

```sh
./vidcopy.sh --dry-run
```

**`DELETE_FROM_PHONE=1` permanently deletes videos from the phone.** Each one is deleted only after its copy is verified to be the same size, but clips of one second or less (`MIN_DURATION_MS`) are deleted without being copied. Videos copied before you turned this on are deleted too, even if you have since removed the copy from your Mac. Do a dry run first.

The log is at `~/.local/state/vidcopy/vidcopy.log`.

## License

[MIT](LICENSE)
