# 图片视频下载 (LivePhotoApp)

> 2026-12-02 更新：新增携程酒店、美团酒店下载，iOS 15.0–27 通用。
> - 携程酒店：粘贴酒店链接即可下载全部原图，不用登录；原图 = 去掉尺寸参数的裸地址，缩略图用无水印的 _W_ 版。
> - 美团酒店：粘贴酒店链接下载全部原图，按房型分组，存到以酒店名命名的相册、每房型一个专辑；美团网页要登录，App 内置浏览器登录后点「抓取图片」即可，登录只留在本机浏览器里。
> - 发布：解析完点「转到携程发布」/「转到美团」，文案已复制、图片已存相册，再打开对应 App 手动发笔记（携程、美团都没有可带文案直达发布页的公开接口）。
> - 登录 + 网页发笔记（2026-12-02 新增）：首页有「登录携程」「登录美团」按钮，在 App 内置浏览器里短信登录一次，登录状态保存在本 App 里。携程点「在网页发笔记（携程内容中心）」，直接打开官方内容中心 we.ctrip.com（已核实），登录过的直接落在内容中心里发笔记；没登录过的，这个页面本身就是登录页。注意：在本 App 里登录，不会同步登录到携程 / 美团 App 里，它们各有自己的登录状态。美团的网页发布地址没能核实（云端浏览器被美团验证墙挡住），所以美团发笔记仍走 App 跳转，登录美团主要方便酒店图片下载。
> - 通用：部署目标 iOS 15.0，代码只用 iOS 15 就有的 API；iOS 16+ 用 NavigationStack，iOS 15 用 NavigationView；最新 Xcode 编译。

A standalone native iOS app (Swift + SwiftUI) that downloads Xiaohongshu
Live Photos and saves them as real Live Photos to the iPhone Photos library
(long-press to play, LIVE badge). No third-party dependencies, no web page,
no Shortcut — a real app installed on the iPhone.

## What it does

1. Paste a Xiaohongshu note link
   (e.g. `https://www.xiaohongshu.com/explore/<id>?xsec_token=...`).
2. Tap **解析** (Parse). The app fetches the note page with a desktop Chrome
   User-Agent and no Referer header, reads `window.__INITIAL_STATE__`, and
   lists every Live Photo in the note (still-image thumbnail + size).
3. Tap **保存到相册** on one row, or **全部保存** for all of them. Each Live
   Photo is saved to Photos as a real Live Photo (`.photo` + `.pairedVideo`
   in one `PHAssetCreationRequest`).

## Project info

- **Bundle ID:** `com.hatoyo.livephoto`
- **Display name:** 实况下载
- **Deployment target:** iOS 15.0, iPhone portrait only
- **Language:** Swift 5, SwiftUI. Frameworks used: SwiftUI, Photos, Foundation, UIKit.
- **App icon:** a placeholder icon (coral gradient + Live Photo rings) is
  included in `Assets.xcassets/AppIcon.appiconset`. Replace it with a final
  design if desired.

## How it works (technical notes)

- The note page is fetched with `URLSession` using exactly these headers and
  **no Referer** (sending Referer makes Xiaohongshu redirect to `/login`):
  `User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36
  (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36`,
  `Accept: text/html,...`, `Accept-Language: en-us,en;q=0.5`,
  `Sec-Fetch-Mode: navigate`, `Accept-Encoding: gzip, deflate, br`.
  Cookies are kept across the redirect chain
  (xiaohongshu.com/explore -> rednote.com/discovery/item/&lt;id&gt;) via the
  shared `HTTPCookieStorage`.
- `window.__INITIAL_STATE__` is a JavaScript object literal, not JSON. It is
  sanitized before parsing: `new Set([...])` -> `[...]`, `new Map([])` -> `{}`,
  `new Date(...)` -> `null`, bare `undefined` -> `null`.
- Each Live Photo image has `livePhoto == true`, the still at
  `imageList[i].urlDefault` (WebP) and the motion clip at
  `imageList[i].stream.h264[0].masterUrl` (mp4, fallback `backupUrls[0]`).
  The stream object is keyed by codec (`{h264: [...]}`), not an array.
- The WebP still is decoded with `UIImage` and re-encoded as JPEG (quality
  0.92). The mp4 clip bytes are written to a `.mov` path. Both are saved in
  one `PHAssetCreationRequest` (`.photo` + `.pairedVideo`).
- The still/video CDN URLs in the note are `http://`; the app upgrades them
  to `https://` (and Info.plist carries an App Transport Security exception
  for `rednotecdn.com` as a fallback).

## Known limitation

The `xsec_token` inside a copied Xiaohongshu link **expires after a few
minutes**. Parse right after copying the link in the Xiaohongshu app. If
parsing fails with a login/expired-link error, copy the link again and retry.

## Build (unsigned .ipa for AltStore sideloading)

This project is built on a cloud Mac (Codemagic free tier) because it needs
Xcode. No code signing is required to compile; the IPA is built unsigned and
installed with AltStore.

### Option A — Codemagic (recommended, no Mac needed)

1. Push this folder to a Git repository (GitHub/GitLab/Bitbucket).
2. In Codemagic, add the repository and choose the **iOS App** workflow
   (or create a custom workflow from `codemagic.yaml` if one is added).
3. Xcode version: use a recent stable one (e.g. **Xcode 15.x or 16.x**).
   The project targets iOS 15.0 and Swift 5, so any Xcode 15+ works.
4. Build settings for an unsigned build:
   - Build command (or Codemagic "Xcode build" step):
     `xcodebuild -project LivePhotoApp.xcodeproj -scheme LivePhotoApp -configuration Release -destination "generic/platform=iOS" -archivePath build/LivePhotoApp.xcarchive archive CODE_SIGNING_ALLOWED=NO`
   - Then export an unsigned IPA from the archive, or use Codemagic's
     "Build unsigned IPA" option if available. The IPA is not signed with an
     Apple Developer certificate; AltStore signs it on the user's own device
     with their free Apple ID.
5. Download the `.ipa` artifact from Codemagic.

### Option B — Local Xcode (on a Mac)

```sh
cd ios-app
xcodebuild -project LivePhotoApp.xcodeproj -scheme LivePhotoApp \
  -configuration Release -destination "generic/platform=iOS" \
  -archivePath build/LivePhotoApp.xcarchive archive \
  CODE_SIGNING_ALLOWED=NO
```

Then export the `.ipa` from the archive (or use
`xcodebuild -exportArchive` with an export options plist that disables
signing), and sideload it with AltStore.

## Install with AltStore

1. Install AltStore on the iPhone (AltStore needs AltServer on a PC/Mac for
   the first install; see https://altstore.io).
2. Send the unsigned `.ipa` to the iPhone (AirDrop, Files, etc.).
3. In AltStore, tap **+** and pick the `.ipa`. AltStore signs it with the
   free Apple ID and installs it.
4. Free Apple IDs: the app must be refreshed every **7 days** (AltStore does
   this automatically when the iPhone is on the same Wi-Fi as the PC running
   AltServer). A paid Apple Developer account ($99/year) removes the 7-day
   limit and allows TestFlight/App Store distribution instead.

## Files

```
LivePhotoApp.xcodeproj/project.pbxproj   Xcode project
LivePhotoApp/LivePhotoApp.swift          @main app entry
LivePhotoApp/ContentView.swift           UI + view model (one screen)
LivePhotoApp/XiaohongshuResolver.swift   note fetch + __INITIAL_STATE__ parse
LivePhotoApp/LivePhotoSaver.swift        WebP->JPEG, mp4->mov, save to Photos
LivePhotoApp/Info.plist                 display name, photo permissions, ATS
LivePhotoApp/Assets.xcassets/           AppIcon + AccentColor
```

## Runtime uncertainty (not yet verified on a real iPhone)

The motion clip is saved by copying the mp4 bytes to a `.mov` path (the h264
stream is compatible with the QuickTime container). `PHAssetCreationRequest`
pairs `.photo` + `.pairedVideo` from one creation request into a Live Photo,
but whether Photos accepts the byte-copied `.mov` as the paired video has not
been verified on a real device yet. If the saved asset does not show the LIVE
badge, the fix is to remux the mp4 to a proper `.mov` with
`AVAssetExportSession` (passthrough preset, no re-encode) in
`LivePhotoSaver.swift` instead of the byte copy.
