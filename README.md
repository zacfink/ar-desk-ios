# AR Desk for iPhone

**Alpha:** it works, but it's rough and features may be missing.

Point your iPhone at a playing card on your desk, and a Mac window is standing on it. This is the phone half. [See what it does](https://github.com/zacfink/ar-desk).

## Install

1. Set up [AR Desk for Mac](https://github.com/zacfink/ar-desk) first. Keep both on the same Wi-Fi.
2. Get Xcode and `brew install xcodegen`.
3. Plug in your iPhone (iOS 17 or later) and run this:

```sh
git clone https://github.com/zacfink/ar-desk-ios.git && cd ar-desk-ios
./install.sh
```

A free Apple account works. The app then lasts 7 days, and running it again renews it.

[MIT licensed](LICENSE)
