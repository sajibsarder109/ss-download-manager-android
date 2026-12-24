# SS Download Manager (SSDM) for Android

A free, open-source, IDM-style download manager for Android — built from
scratch with original code. No serial, no trial, no popups.

> SSDM is a free alternative to Internet Download Manager (IDM) style tools.
> It is not affiliated with Tonec Inc.

## Features

- **Multi-connection segmented downloads** (1–16 connections) with HTTP Range
  requests, automatic single-connection fallback
- **Pause / resume** that survives app restarts (segment state is persisted)
- **Download queue** with max concurrent downloads, pause-all / resume-all
- **YouTube & Facebook video download**: paste or share a video link and pick
  quality (resolution/fps, size when known, audio-only option)
- **Share directly from the YouTube app**: Share → SS Download Manager, and
  the quality picker opens immediately
- **Copy a link, open SSDM**: copied YouTube/Facebook/media links are detected
  on open/resume with a "Link detected — Download?" prompt (each link is only
  offered once per session)
- **Built-in browser** with address/search bar, back/forward/reload, home
  shortcuts (YouTube, Facebook, Google), and media sniffing — a floating
  "⬇ N" button lists detected videos/audio on the page; on YouTube/Facebook
  pages it opens the quality picker
- **Categories** (Video, Music, Images, Documents, Archives, Apps, Other)
  with filter chips, plus a Completed filter and search
- **Batch download** patterns like `file[01-10].zip`
- **Speed limiter** (global, KB/s), **Wi-Fi only** mode
- **Duplicate URL warning**, clipboard link detection
- **Torrent / magnet links** are detected and handed off to an installed
  torrent app (native torrent engine is on the roadmap)
- Material 3 UI, Light/Dark/System theme, **English / বাংলা** interface
- Properties with SHA-256, copy URL, open file, delete with/without file
- **Completed downloads are saved to public `Download/SSDM`** (via
  MediaStore), so every app — gallery, file manager, SS Player, any video
  player — can see and play them. Older completed files are moved there
  automatically on first launch after updating; if saving fails (e.g. no
  free space for the copy) the file stays in the app folder, the item shows
  why, and tapping it retries

## Install

Download the APK for your phone from the
[Releases](https://github.com/sajibsarder109/ss-download-manager-android/releases)
page — most modern phones need the **arm64-v8a** file. Allow "install from
unknown sources" for your browser/file manager when Android asks.

Note: current builds are debug-signed test builds, not Play Store releases.

## বাংলা

SSDM একটি সম্পূর্ণ ফ্রি ডাউনলোড ম্যানেজার। YouTube অ্যাপ থেকে **Share → SS
Download Manager** দিলেই কোয়ালিটি বেছে ডাউনলোড করা যাবে। লিংক কপি করে SSDM
খুললেও "লিংক পাওয়া গেছে — ডাউনলোড করবেন?" বলে সরাসরি ডাউনলোডের সুযোগ দেবে।
এছাড়া আছে মাল্টি-কানেকশন ডাউনলোড, pause/resume, বিল্ট-ইন ব্রাউজার, ব্যাচ
ডাউনলোড আর বাংলা ইন্টারফেস।

## Notes

- Only download content you have the rights to. Users are responsible for
  respecting sites' terms of service and copyright. DRM/protected content
  (e.g. Netflix) cannot be downloaded.
- Facebook extraction works for public videos; private/login-only videos
  will show an error.
- Adaptive YouTube formats marked "no audio" are video-only streams;
  progressive formats (usually up to 720p) include audio.

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE).
Copyright (c) 2026 Sajib Sarder.

SSDM Android uses [NewPipeExtractor](https://github.com/TeamNewPipe/NewPipeExtractor)
for YouTube extraction; NewPipeExtractor is licensed under GPL-3.0-or-later,
so this app is distributed under GPL-3.0 as well.

## Code signing policy

Free code signing provided by [SignPath.io](https://about.signpath.io/),
certificate by [SignPath Foundation](https://signpath.org/).

SSDM releases are built from this public repository. Only the project
maintainer (Sajib Sarder, GitHub: sajibsarder109) can approve releases for
signing.
