# paperpaper

[![CI](https://github.com/EthanPany/paperpaper-wallpaper-app/actions/workflows/ci.yml/badge.svg)](https://github.com/EthanPany/paperpaper-wallpaper-app/actions/workflows/ci.yml)

A macOS app that rotates a fresh photograph onto your desktop on whatever schedule you like, and writes a short note about the place in each shot — quietly, on your own machine.

- **Place-aware** — reads the signs in each photo (theatre marquees, station boards, store fronts) along with EXIF GPS to identify what you're looking at. No best-guess hallucinations: when it doesn't know, it doesn't say.
- **Actually nearby** — the search asks for your city *with its state or country attached*, then checks each result's own coordinates and country before applying it. A "Berkeley" query can't land on the one in Gloucestershire.
- **Local AI by default** — the architecture-recognition agent runs through [Ollama](https://ollama.com) on your Mac, and nothing leaves the machine. You can point it at an OpenAI-compatible cloud API instead (DeepSeek, OpenAI, OpenRouter, Groq, LM Studio); that's opt-in, and the setting says plainly that the photo and its metadata are then sent to the service you chose.
- **Built-in widgets** — three styles (Photo, Card, Clear) in three sizes, each with a length-tuned AI caption.
- **iCloud sync** — config-only sync between your own Macs via `NSUbiquitousKeyValueStore`. Photos stay local.
- **Menu bar first** — quick rotate, regenerate, reapply, pause from a popover.

Photos come from [Unsplash](https://unsplash.com) with full photographer attribution.

![paperpaper on the desktop, with its widgets](media/processed/desktop-01.png)

## Status

Version 1.0 is being prepared for the Mac App Store (bundle ID `me.ethanpan.paperpaper`). Until it is listed, this repository is the source of record: build it yourself or use a build from [Releases](https://github.com/EthanPany/paperpaper-wallpaper-app/releases).

## Requirements

- macOS 26 or later (Apple silicon or Intel)
- To build: Xcode 26 or later
- Optional: [Ollama](https://ollama.com) running locally, with `ollama pull qwen3-vl:2b-instruct`, for AI captions. Or any OpenAI-compatible cloud API (DeepSeek, OpenAI, OpenRouter, Groq, LM Studio) set up in Connections. Without either, the app still rotates wallpapers; captions just stay blank.
- Optional: a free [Unsplash API access key](https://unsplash.com/developers). The app guides you through getting one on first launch.

## Install

- **Mac App Store**: once it is listed. This is the version with iCloud sync and widgets fully working.
- **GitHub Releases**: download `paperpaper-<version>.zip` from [Releases](https://github.com/EthanPany/paperpaper-wallpaper-app/releases), unzip it and move `paperpaper.app` to `/Applications`.
- **From source**: see [Build](#build).

## First run

1. **Gatekeeper.** Release builds from GitHub are ad-hoc signed and not notarized, so macOS will refuse to open them at first ("cannot be opened" / "Apple could not verify"). Either right-click the app and choose **Open**, or allow it under **System Settings → Privacy & Security → Open Anyway**. From a terminal, `xattr -dr com.apple.quarantine /Applications/paperpaper.app` does the same thing.
2. **Menu bar.** paperpaper runs as a menu bar app (no Dock icon). Click its menu bar icon for the popover; the main window opens from there.
3. **Unsplash key.** Settings → Connections. Paste an Unsplash access key; the link next to the field explains how to get one.
4. **Location (optional).** For "nearby" photos the app asks for location access. Decline and it searches worldwide instead. You can change this in Settings → Schedule.
5. **Captions (optional).** Start Ollama with a vision model, or choose a cloud provider in Settings → Connections.

Builds you make yourself or download from Releases are not signed with the App Store entitlements, so iCloud sync and the App Group that feeds the widgets are not available in them. Use the App Store version, or sign with your own team in Xcode, if you need those.

## Build

```bash
git clone https://github.com/EthanPany/paperpaper-wallpaper-app.git
cd paperpaper-wallpaper-app
open paperpaper.xcodeproj
# In Xcode: pick the paperpaper scheme and "My Mac", set your own team
# under Signing & Capabilities, then Run.
```

Headless, without signing (this is what CI runs):

```bash
xcodebuild test \
  -project paperpaper.xcodeproj \
  -scheme paperpaper \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO
```

## Releases and CI

- **CI** (`.github/workflows/ci.yml`) builds the app and runs the unit tests on a macOS runner for every pull request and every push to `main`. `main` is protected: changes land through a pull request with CI passing.
- **GitHub Releases** (`.github/workflows/release.yml`): push a tag like `v1.0.1` and the workflow builds the Release configuration, ad-hoc signs it, zips `paperpaper.app` and attaches the zip to a GitHub Release for that tag.
  - Optional repository secrets turn on proper signing: `MACOS_CERTIFICATE_P12_BASE64`, `MACOS_CERTIFICATE_PASSWORD` and `MACOS_SIGNING_IDENTITY` (a Developer ID Application certificate) sign the app; adding `NOTARY_API_KEY_P8_BASE64`, `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID` (an App Store Connect API key) also notarizes and staples it. None of these are set today.
- **Mac App Store** builds are archived and uploaded from a Mac with the team's distribution certificates (Xcode Organizer, or `xcodebuild archive` + `-exportArchive`). Bump `CURRENT_PROJECT_VERSION` for every upload.

## Architecture

```
paperpaper/                 main app target
  App/                      AppDelegate, MenuBarContent, MainWindowRouter
  Engine/                   RotationEngine — schedules and triggers rotations
  Features/
    Now/                    NowView — main window glass card
    Discover/               topic search + manual photo picking
    Connections/            Unsplash + AI provider setup, status
    Rotation/               Schedule pane: rotation rule editor, status
    Sync/ Cache/ Advanced/  remaining settings panes
  Models/                   SwiftData @Model types — Photo, Enrichment, ExifRecord, etc.
  Services/
    UnsplashService.swift   REST client — search, random, downloadLocation tracking
    PlaceVerifier.swift     locality gate — rejects candidates whose own
                            metadata places them somewhere other than near you
    OllamaService.swift     /api/chat with manual JSON serialization to dodge
                            tool-spec stringification bugs in qwen3-vl
    ArchitectureAgent.swift vision + MapKit + web_search agent loop
    WallpaperApplier.swift  apply / reapply / write widget payload / enrich
    WallpaperService.swift  NSWorkspace setDesktopImageURL on all screens
    iCloudSyncCoordinator   KVS-only config sync across user's Macs
    Store.swift             SwiftData stack (CloudKit pinned to .none)
  Shared/
    WidgetPayload.swift     Codable struct shared with the widget extension
                            via App Group group.me.ethanpan.paperpaper

paperpaperWidget/           WidgetKit extension
  paperpaperWidget.swift    AppIntentConfiguration with photo/architecture mode
                            and Photo / Card / Clear layouts at 3 sizes
  WidgetPayload.swift       extension's read-side copy (App Group + UserDefaults)

AppStore/                   App Store Connect listing source-of-truth
  listing.md                description, keywords, review notes
  privacy.md                privacy policy hosted at the support URL
  screenshots.md            capture plan
  preflight.md              archive checklist

media/                      icon source + raw + processed screenshots
```

## How a rotation picks a photo

1. **Query ladder** — `"<topic> <city> <state>"` → `"<city> <state>"` → `"<topic> <city>"` → `"<topic> <country>"` → `"<topic>"`. Each rung knows how strictly its results must prove they're local.
2. **Locality gate** (`PlaceVerifier`) — every candidate is checked against its own Unsplash metadata: coordinates within your radius, or a country that matches yours. Out-of-region results are dropped and the ladder moves on. Photos with no location data are allowed but ranked below confirmed ones (or excluded entirely in "only confirmed near me" mode).
3. **Model check, as the first turn of the caption conversation** — for a location-biased pick that metadata couldn't confirm, the vision model is asked whether the image contradicts the region. A confident, explained "no" marks the photo rejected *for that region* in the database and the engine picks another. A "yes" hands the same conversation to the caption pass, so the image and metadata are a cached prefix rather than a second upload.
4. **Dedup** — photos inside the repeat cooldown, the photo currently on screen, and anything you hid with the "not this one" button are all excluded. If `/photos/random` keeps returning the same handful, a paged `/search/photos` call widens the pool before the engine falls back to re-showing anything.
5. **Ranking** — locality confidence, plus brightness vs. the sun's altitude when Match Daylight is on.
6. **Provenance** — Settings → Schedule → Status shows whether the photo you're looking at was confirmed near you or came from the worldwide fallback.

A scheduled rotation is never silently dropped. If you're offline, on battery, asleep or quit, it stays *owed* (persisted across launches) and runs within seconds of the blocking condition clearing.

## How the agent works

`ArchitectureAgent.swift` runs an iterative tool-using loop against the configured vision model (local Ollama by default, or an OpenAI-compatible API). The model sees the wallpaper image plus everything the app already knows (Unsplash description, EXIF GPS, area string, MapKit nearby landmarks). It can call:

- `mapkit_search(query, lat?, lon?, radius?)` — Apple Maps local search
- `web_search(query)` — Ollama-hosted web search (when an API key is set)
- `commit_enrichment(building_name?, location, blurb_short, blurb_medium, blurb_long)` — terminal call

The system prompt teaches it to (a) read visible text in the image first, (b) treat chain storefronts as tenants not subjects, and (c) keep architect/year/style as prose inside the blurbs rather than separate fields. Three blurb lengths feed the small / medium / large widgets respectively. If the model exhausts its iterations without committing, a final text-JSON pass forces a commit. Failed runs leave `enrichedAt = nil` so the next view of that photo re-runs.

## License & credits

App source: © 2026 Ethan Pan. All rights reserved. No open-source license has been chosen yet.

Photos and photo metadata are served by Unsplash and remain credited to the photographers shown in-app.

The architecture caption agent runs locally via Ollama by default. If you opt into a cloud provider in Connections, the wallpaper image and its metadata go to that provider instead. See the [privacy policy](privacy.md).

## Support

[github.com/EthanPany/paperpaper-wallpaper-app/issues](https://github.com/EthanPany/paperpaper-wallpaper-app/issues) · pyy122759996@gmail.com
