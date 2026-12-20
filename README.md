# Vid2Live

iOS app that turns any video into an Apple Live Photo.

Pick a video (Photos library or Files), slide to the frame you want as the still,
and Vid2Live keeps a 3-second window around it, writes the Live Photo metadata,
shows a real `PHLivePhotoView` preview, then saves the pair to your photo library.

## How it works

A Live Photo is two files that share a UUID:

| File | Metadata |
| --- | --- |
| `IMG_xxxx.jpg` | Apple maker note, tag `0x11` (key `"17"`) = UUID |
| `IMG_xxxx.mov` | `com.apple.quicktime.content.identifier` = UUID, plus a `com.apple.quicktime.still-image-time` timed metadata track |

The app:

1. Renders the chosen frame with `AVAssetImageGenerator`.
2. Writes the still as JPEG with `kCGImagePropertyMakerAppleDictionary`.
3. Trims 3 s around the key frame with `AVAssetExportSession`.
4. Remuxes with `AVAssetReader`/`AVAssetWriter`, injecting the content identifier
   and the `mebx` still-image-time sample.
5. Loads the pair with `PHLivePhoto.request(...)` for preview.
6. Saves via `PHAssetCreationRequest` using `.photo` + `.pairedVideo`.

No private APIs, no jailbreak required.

## Build the IPA

The repo includes a GitHub Actions workflow (`.github/workflows/build.yml`) that
builds on a macOS runner and uploads `Vid2Live.ipa` as an artifact.

Locally on a Mac:

```bash
brew install xcodegen
xcodegen generate
open Vid2Live.xcodeproj
```

Or from the command line:

```bash
xcodebuild -project Vid2Live.xcodeproj -scheme Vid2Live \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

## Install the IPA

The IPA is unsigned. On a stock iPhone, sign it with your Apple ID:

- **Windows / macOS:** Sideloadly (USB) — free Apple ID works, re-sign every 7 days.
- **AltStore / SideStore** — same 7-day limit with a free account.
- **TrollStore** — installs the ad-hoc signed IPA permanently (supported iOS versions only).
- **Paid developer account** — sign once, valid for a year.

## Notes

- Live Photos are 3 seconds by design; the app clamps the window to the video length.
- HDR/HEVC sources are re-encoded to H.264 by the export preset.
- Minimum iOS 16 (SwiftUI `PhotosPicker`).
