# YT Grab

Download YouTube videos and music with [yt-dlp](https://github.com/yt-dlp/yt-dlp).

## iPhone / iPad (`ios/`)

A SwiftUI app with Python 3.13 and yt-dlp built in. GitHub Actions builds it on every push
(`.github/workflows/ios.yml`) and publishes a beta release with `YT-Grab.ipa`.

Install with SideStore, or add this source to SideStore for updates:

    https://raw.githubusercontent.com/Nichtpio1/YT-grab/main/source.json

How it works without ffmpeg (iOS can't run other programs):

- YouTube's JavaScript challenges are solved with the system JavaScriptCore (`ios/python/ytgrab_ios.py`)
- video (H.264) and audio (AAC) are downloaded separately and joined with AVFoundation (`ios/Sources/MediaJoin.swift`)
- titles and covers are written with mutagen

Build locally on a Mac: `ios/build.sh iphoneos 1.0 1` (needs Xcode and Python 3.13).
