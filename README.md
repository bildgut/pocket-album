<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Resources/Marke/banner-dunkel.png">
    <img alt="Pocket Album for Immich" src="Resources/Marke/banner-hell.png" width="640">
  </picture>
</p>

# Pocket Album for Immich

**Your albums and photos from your own [Immich](https://immich.app/) server — fast to show, easy to find, and even offline.**

Pocket Album is a native iOS client written in Swift, SwiftUI and SwiftData.

> Unofficial. Pocket Album is not affiliated with or endorsed by the Immich project.

<p align="center">
  <img src="docs/screenshots/2-photos-bento.jpg" width="180" alt="Photos with Bento collage selection">
  <img src="docs/screenshots/3-bento-studio.jpg" width="180" alt="Bento & Photo Studio">
  <img src="docs/screenshots/4-analog-film.jpg" width="180" alt="35mm Kodak Portra 400 Film Studio">
  <img src="docs/screenshots/6-swipe-deck.jpg" width="180" alt="30-day swipe deck">
</p>
<p align="center">
  <img src="docs/screenshots/5-explore.jpg" width="180" alt="Explore by people and places">
  <img src="docs/screenshots/7-offline.jpg" width="180" alt="Prioritized offline sources">
  <img src="docs/screenshots/1-albums.jpg" width="180" alt="Albums with favorites">
  <img src="docs/screenshots/8-viewer-info.jpg" width="180" alt="Photo info sheet with EXIF and Apple Maps">
</p>
<p align="center">
  <img src="docs/screenshots/studio/bento-grid.jpg" width="180" alt="Bento Grid Studio export">
  <img src="docs/screenshots/studio/analog-35mm.jpg" width="180" alt="35mm Portra 400 Studio export">
  <img src="docs/screenshots/studio/exif-gallery.jpg" width="180" alt="EXIF Gallery Studio export">
  <img src="docs/screenshots/studio/polaroid-table.jpg" width="180" alt="Polaroid Table Studio export">
</p>

<sub>Screenshots use a demo server. Photos of people are from <a href="https://www.pexels.com">Pexels</a>.</sub>

## Why another Immich iOS app?

The [official Immich app](https://github.com/immich-app/immich) is excellent — it backs up your
phone, manages your library and does far more than Pocket Album ever will. Use it.

Pocket Album does one thing: **showing and finding** photos. It has no backup and no upload.
What it focuses on instead:

- **Photos or albums first.** Opens on your photos by default, or switch to albums first in Settings.
- **Deliberately offline.** Pick the albums, favorites or people you want on the phone; they're
  downloaded and work without any connection — on a plane, at grandma's, in a basement.
- **Find it in two taps.** Start from a person, a country, a year — or just type
  “Anna 2019”, “Italy last summer” or “beach”.
- **A slideshow for the TV.** AirPlay or an external display shows the photos full screen
  while the phone becomes the remote.
- **Native.** Swift and SwiftUI throughout, no cross-platform layer.

It runs happily next to the official app on the same phone and server.

## Features

- **Bento & Photo Studio** — long-press up to 9 photos in Photos, Albums, or Explore to create Bento Grids, EXIF Gallery frames, Magazine covers, Color Swatches, 35mm & 120 Analog Film frames (Portra 400, Tri-X 400, 800T), Contact Sheets, Cinema Strips, Polaroid Tables, or 2–5 slide Carousels — rendered on-device in CoreGraphics & Vision
- **Albums** — your own and shared albums with search; keep any album on the phone for offline viewing
- **Offline sources** — besides albums, keep your favorites, the last 3–30 days or chosen people
  on the phone (people are picked from a grid of faces); drag the sources into the order they
  should load. A progress bar shows what is still coming, downloads refresh in the background
  as far as iOS allows, and *Settings → Offline → Download Log* helps when a slow connection
  makes them stall
- **Photos** — your whole library, grouped by day with a Liquid Glass date scroller and pinch-to-resize grid, filterable by photos/videos, plus a 30-day swipe deck to quickly favorite photos or collect shots for the trash
- **Explore**
  - search that understands people, years, time spans (“last summer”, “since 2020”),
    countries (also in German), cities, “videos” and “favorites”; anything else goes to
    Immich's smart search (CLIP)
  - recent searches, your most photographed people, countries and years as entry points
  - combine freely: country + year + people, refine with city, year and people chips
- **Viewer** — smooth in-place grid transitions, Live Photos, pinch-to-zoom video playback with Liquid Glass scrubber, favorite, move to trash, Shared Links, and an info sheet with date, camera, exposure, file data and a map of where the photo was taken
- **Files & iMessage extensions** — browse Immich albums inside the Apple Files app (`PocketAlbumFileProvider`) and create or send Bento collages directly inside Messages (`PocketAlbumMessages`)
- **Slideshow** — also on AirPlay / an external display, with the phone as remote
- **Guided setup** — animated intro, live server check, API key check that shows what the key
  may do, password login, or OAuth / OIDC & Passkey sign-in
- English and German, light and dark mode, an app icon that follows the system look (light, dark, tinted, clear)

### Smart Albums (optional)

An extra *Smart Albums* section appears in the Albums tab only if your server has albums whose
name starts with `✦ ` (a four-pointed star followed by a space). These are created by a
companion Mac app that isn't public yet; the phone doesn't evaluate any rules, it just collects
albums with that prefix. You can name an album that way yourself if you like the separate section.

## Install

**Beta via TestFlight:** [join the public beta](https://testflight.apple.com/join/YW8NumYY) (free, iPhone with iOS 26 or later; you need the TestFlight app from the App Store).

Pocket Album is not in the App Store yet. If you prefer, you can also build it yourself (see [Building](#building)).

## Requirements

- iPhone or iPad with iOS 26 or later
- An Immich server, **v3.2.0 or later**

### API key permissions

Create a key in Immich (web → Account Settings → API Keys) with these permissions — or use
“sign in instead” during setup and the app creates one for you.

| Permission | Needed for |
|---|---|
| `album.read` | albums (required) |
| `asset.read`, `asset.view` | photos, search, thumbnails, video playback |
| `asset.download` | offline albums, sharing originals |
| `asset.statistics` | counts and filter chips in Explore |
| `person.read` | people in Explore |
| `user.read` | recognizing a switch to another account (clears the previous account's cache) |
| `asset.update` *(optional)* | favorite button |
| `asset.delete` *(optional)* | move to trash |

Want a read-only app? Leave out `asset.update` and `asset.delete` — the favorite and trash
buttons disappear. Without `person.read`, Explore simply has no people section.

## Building

You need Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
cp Local.xcconfig.example Local.xcconfig   # team ID only needed for a real device
xcodegen generate
open PocketAlbum.xcodeproj
```

The app scheme is **`ImmichPhone`** (the target kept its original name); pick it and run on
a simulator. For a real iPhone, put your team ID and a bundle ID prefix of your own into
`Local.xcconfig`.

Run the tests:

```bash
xcodebuild test -project PocketAlbum.xcodeproj -scheme ImmichPhoneTests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=latest'
```

## Project layout

| Path | What |
|---|---|
| `Sources/Shared` | Platform-neutral core: API client, models, search parser, caching |
| `Sources/ImmichPhone` | The iOS app |
| `Tests/ImmichPhoneTests` | Tests (Swift Testing) |

The only third-party dependency is [Nuke](https://github.com/kean/Nuke) for image loading.

A note on the code: Pocket Album grew out of a private Mac client, and the shared core still
contains code only that app uses. Code comments and many identifiers are in German; the UI is
fully localized.

## Privacy

Pocket Album talks only to the server you enter, with one optional exception: the map in the
photo info sheet uses Apple Maps, so opening it for a photo with a location shows that location
to Apple's map service. No analytics, no crash reporting, no
third-party services. Your API key is stored on the phone in a file only the app can read,
protected by iOS data protection and excluded from backups; if you use “sign in instead”,
your password is used once to create a key and is never stored. Details: [PRIVACY.md](PRIVACY.md).

Plain `http://` addresses are allowed so that servers on your home network or VPN work.
Your API key travels unencrypted in that case — use `https://` whenever you reach your
server over the internet.

## Support and security

Questions and bugs: [GitHub Issues](https://github.com/bildgut/pocket-album/issues).
Security problems: please report them privately, see [SECURITY.md](SECURITY.md).

## License

MIT — see [LICENSE](LICENSE).
