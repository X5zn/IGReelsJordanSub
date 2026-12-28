# Phase 1 Reconnaissance Report — Beegram.ipa

All facts below were extracted directly from the untouched target IPA
(`C:\Users\User\Downloads\Beegram.ipa`) by `scripts/recon_beegram.py` and
`scripts/macho_objc.py`. Nothing is guessed: every app class, selector, type
encoding, and ivar used by `src/IGRSUBBridge.m` is backed by the binary that
contains it.

## 1. Target IPA identity (pinned)

| Property | Verified value |
| --- | --- |
| File | `Beegram.ipa` (untouched) |
| Size | 431,788,328 bytes |
| SHA-256 | `a2291460e5c272344adb5be9624541713eb7f32500866e5a4813e25030f79494` |
| `CFBundleIdentifier` | `com.burbn.instagram` |
| `CFBundleName` / `CFBundleDisplayName` | `Beegram` / `Beegram` |
| `CFBundleExecutable` | `Instagram` |
| `CFBundleShortVersionString` | `458.0.0` |
| `CFBundleVersion` | `1131889781` |
| `MinimumOSVersion` | `16.0` |
| `UIDeviceFamily` | `[2, 1]` (iPad, iPhone) |

The IPA hash and size are pinned in `scripts/verify_symbols.py`
(`EXPECTED_IPA_SHA256`, `EXPECTED_IPA_SIZE`) and recorded in
`recon/verified_symbols.json`. The final injected IPA is written to `dist/`
and the original download is never modified.

## 2. Container inventory

* App root: `Payload/Instagram.app/`
* Existing embedded frameworks (`Payload/Instagram.app/Frameworks/`):
  * `CydiaSubstrate.framework`
  * `FBSharedFramework.framework`
  * `GoogleCast.framework`
  * `SpotifyiOS.framework`
  * `libavcodec.framework`
  * `libavutil.framework`
  * `libmobile_first_frame_pipeline.framework`
* Existing tweak binaries: `Payload/Instagram.app/Beegram.dylib`,
  `Payload/Instagram.app/Frameworks/BeegramNSE.dylib`
* No standalone `InstagramAppCoreFramework` binary at the app root.
* Existing `Info.plist`, frameworks, dylibs, and resources are preserved
  byte-for-byte in the injected output (only one new dylib file and one new
  `LC_LOAD_DYLIB` entry are added).

## 3. Main executable (`Payload/Instagram.app/Instagram`)

| Property | Verified value |
| --- | --- |
| Size | 439,003,616 bytes |
| Mach-O | 64-bit ARM64 (`cputype` 16777228 = `CPU_TYPE_ARM64`) |
| File type | 2 (`MH_EXECUTE`) |
| `LC_LOAD_DYLIB` count | 154 |
| Last `LC_LOAD_DYLIB` | `@executable_path/Beegram.dylib` |
| `LC_RPATH` | `@executable_path/Frameworks` |

The existing `Beegram.dylib` is loaded by the main executable via
`@executable_path/Beegram.dylib`, i.e. relative to the app executable. Our
dylib follows the same verified convention: install name
`@executable_path/IGReelsJordanSub.dylib`, placed at
`Payload/Instagram.app/IGReelsJordanSub.dylib`, and linked from the main
executable with an added `LC_LOAD_DYLIB` of the same path.

## 4. Existing `Beegram.dylib` (for context only — never linked by us)

| Property | Verified value |
| --- | --- |
| `LC_ID_DYLIB` | `/Library/MobileSubstrate/DynamicLibraries/Beegram.dylib` |
| Links `CydiaSubstrate` | yes (`@rpath/CydiaSubstrate.framework/CydiaSubstrate`) |
| Undefined symbols | 825 |
| Imports `_MSHookMessageEx` | yes |
| `LC_RPATH` | `/usr/lib/swift`, `/usr/lib/libswift/stable`, `@executable_path/Frameworks`, `@loader_path/Frameworks` |

`FBSharedFramework` is identified as `@rpath/FBSharedFramework` (54,590,176
bytes). Beegram.dylib itself uses the same menu classes we hook
(`IGActionSheetController`, `IGActionSheetControllerAction`, `IGDSMenuItem`),
which confirms the menu-row injection strategy matches a tweak already
proven to run in this exact binary.

Our dylib does **not** link CydiaSubstrate, ElleKit, or any hooking library.
It uses only Apple's Objective-C runtime (`<objc/runtime.h>`:
`class_getInstanceMethod`, `method_setImplementation`) and standard iOS
system frameworks.

## 5. Verified symbol table (63 required checks)

Symbols are parsed with `scripts/macho_objc.py` (custom Mach-O / ObjC
metadata parser; LIEF's bundled Python binding has no ObjC metadata support
and a full parse of the 439 MB main binary exceeded the 120 s budget, so the
parser filters to the required classes only). The canonical spec lives in
`scripts/verify_symbols.py` (`REQUIRED_SYMBOLS`) and is verified against the
real IPA binaries (or, on CI without the IPA, against the IPA-derived manifest
`recon/verified_symbols.json` pinned to the IPA SHA-256).

Summary: **12 classes, 38 distinct selectors, 3 ivars; 12 + 48 + 3 = 63
checks; 0 missing, 0 guessed.**

### `Instagram` main executable

| Class | Verified methods (exact type encoding) | Verified ivars |
| --- | --- | --- |
| `IGSundialViewerVideoCell` | `playWithReason:` `v24@0:8q16`; `sundialVideoPlaybackViewDidStartPlaying:` `v24@0:8@16`; `sundialVideoPlaybackViewDidLoadVideo:` `v24@0:8@16`; `layoutSubviews` `v16@0:8`; `prepareForReuse` `v16@0:8`; `currentPlaybackTime` `d16@0:8`; `mediaPk` `@16@0:8`; `videoView` `@16@0:8`; `mediaView` `@16@0:8` | — |
| `IGSundialViewerCarouselCell` | `carouselVideoCellDidStartPlaying:` `v24@0:8@16`; `layoutSubviews` `v16@0:8`; `prepareForReuse` `v16@0:8`; `currentPlaybackTime` `d16@0:8`; `videoCell` `@16@0:8`; `mediaView` `@16@0:8` | — |
| `IGFeedItemVideoView` | `videoURLProvider` `@16@0:8` | `_video` `@"IGVideo"` |
| `_TtC30IGSundialCommonUIVideoPlayback26IGSundialVideoPlaybackView` | `videoURLProvider` `@16@0:8`; `videoViewIfAvailable` `@16@0:8` | — |
| `_TtC30IGSundialCommonUIVideoPlayback32IGSundialModernVideoPlaybackView` | `videoView` `@16@0:8`; `videoViewIfAvailable` `@16@0:8`; `currentPlaybackTime` `d16@0:8`; `mediaView` `@16@0:8` | `video` `""`; `videoURL` `""` (Swift ivars, empty encoding) |
| `_TtC11IGVideoView11IGVideoView` | `videoURLProvider` `@16@0:8` | — |

Notes:
* `IGVideo` has **no** `video` selector; the verified media accessors are
  `dashManifestData`, `videoURLForCurrentNetworkConditions`, `allVideoURLs`,
  and `mediaID`.
* `IGSundialViewerCarouselCell` has no `mediaPk` or `videoView`; the bridge
  guards every optional helper with `respondsToSelector:`.
* Swift playback-view ivars (`video`, `videoURL`) carry empty type encodings,
  so the `_video` ivar fallback is only attempted when the runtime type
  encoding starts with `@` (verified on `IGFeedItemVideoView._video`).

### `FBSharedFramework` (`Payload/Instagram.app/Frameworks/FBSharedFramework.framework/FBSharedFramework`)

| Class | Verified methods (exact type encoding) |
| --- | --- |
| `IGActionSheetController` | `initWithActions:` `@24@0:8@16`; `initWithActions:impressionTag:` `@32@0:8@16@24`; `initWithActions:gnvContentMetadata:impressionTag:` `@40@0:8@16@24@32`; `initWithHeader:actions:gnvContentMetadata:impressionTag:` `@48@0:8@16@24@32@40`; `initWithHeader:primaryText:secondaryText:actions:layoutSpec:impressionTag:` `@64@0:8@16@24@32@40@48@56` |
| `IGActionSheetControllerAction` | `initWithTitle:subtitle:style:handler:accessibilityIdentifier:accessibilityLabel:` `@64@0:8@16@24q32@?40@48@56` |
| `IGDSMenu` | `initWithMenuItems:` `@24@0:8@16`; `initWithMenuItems:edr:` `@28@0:8@16B24`; `initWithMenuItems:edr:headerLabelText:` `@36@0:8@16B24@28`; `initWithMenuItems:edr:headerLabelText:enableScrollToDismiss:` `@40@0:8@16B24@28B36`; `initWithMenuItemsWithoutUIWindow:edr:headerLabelText:` `@36@0:8@16B24@28` |
| `IGDSMenuItem` | `initWithTitle:image:handler:` `@40@0:8@16@24@?32` |
| `IGVideo` | `dashManifestData` `@16@0:8`; `videoURLForCurrentNetworkConditions` `@16@0:8`; `allVideoURLs` `@16@0:8`; `mediaID` `@16@0:8` |

### `Beegram` (`Payload/Instagram.app/Beegram.dylib`)

| Class | Verified methods (exact type encoding) |
| --- | --- |
| `SettingsViewController` | `numberOfSectionsInTableView:` `q24@0:8@16`; `tableView:numberOfRowsInSection:` `q32@0:8@16q24`; `tableView:cellForRowAtIndexPath:` `@32@0:8@16@24`; `tableView:didSelectRowAtIndexPath:` `v32@0:8@16@24`; `tableView:viewForHeaderInSection:` `@32@0:8@16q24`; `tableView:viewForFooterInSection:` `@32@0:8@16q24`; `tableView:titleForFooterInSection:` `@32@0:8@16q24`; `tableView:willDisplayCell:forRowAtIndexPath:` `v40@0:8@16@24@32`; `sectionTitleForSection:` `@24@0:8q16` |

## 6. Bridge hook map (`src/IGRSUBBridge.m`)

The bridge uses a pure runtime approach. All app symbol strings live directly
inside `NSClassFromString(@"...")`, `NSSelectorFromString(@"...")`, and
`IGRSUBReadObjectIvar(..., "_video")` calls so the verifier regex covers every
one of them:

* **Bridge literals:** 7 classes, 37 selectors, 1 ivar — all verified.
* **No compile-time categories** on private classes; no direct app headers.
* **Swizzling:** `class_getInstanceMethod` + `method_setImplementation` with
  the original IMP saved and called through the correct ABI signature.
* **Install:** `__attribute__((constructor))` → `+[IGRSUBBridge sharedBridge]`
  → `-installHooks` (main thread, `dispatch_once`-style guard). No UI, alerts,
  banners, toasts, or logs are produced on launch.

| Target | Hooked selectors | Purpose |
| --- | --- | --- |
| `IGSundialViewerVideoCell` | `playWithReason:`, `sundialVideoPlaybackViewDidStartPlaying:`, `sundialVideoPlaybackViewDidLoadVideo:`, `layoutSubviews`, `prepareForReuse` | Attach caption overlay to cell, resolve media info, activate translation on playback, re-attach on layout, deactivate on reuse |
| `IGSundialViewerCarouselCell` | `carouselVideoCellDidStartPlaying:`, `layoutSubviews`, `prepareForReuse` | Same lifecycle for carousel Reels |
| `IGActionSheetController` | all 5 verified `init…` initializers | Append one `IGActionSheetControllerAction` row (`ترجمة الريلز الأردنية`) |
| `IGDSMenu` | all 5 verified `init…` initializers | Append one `IGDSMenuItem` row |
| `SettingsViewController` | `numberOfSectionsInTableView:`, `tableView:numberOfRowsInSection:`, `tableView:cellForRowAtIndexPath:`, `tableView:didSelectRowAtIndexPath:`, `tableView:viewForHeaderInSection:`, `tableView:viewForFooterInSection:`, `tableView:titleForFooterInSection:`, `tableView:willDisplayCell:forRowAtIndexPath:` | Append one subtitle-style row (`IGRSUBJordanianSubtitlesCell`) in a final section; selecting it presents the native settings sheet |

Runtime safety measures:
* Menu dedupe uses an associated-object marker (`kIGRSUBMarkerAssociationKey`)
  instead of fragile title matching.
* Settings presentation from a menu action is deferred `0.6 s` on the main
  queue so the menu dismissal animation completes first.
* Media resolution walks candidate objects (`videoCell`, `videoView`,
  `mediaView`, `videoViewIfAvailable`, second-level children), uses
  `videoURLProvider` / direct `dashManifestData` / `_video` ivar fallback, and
  only activates when both a media ID and either DASH XML or a fallback URL
  are present.
* `currentTimeProvider` calls `currentPlaybackTime` on the weak attach cell.
* Cell activation is deduplicated by active cell + media ID.

## 7. Verification results

```
$ python scripts/recon_beegram.py
RECON PASS: IPA metadata, load commands, and 100% of bridge symbols verified (0 missing, 0 guessed).

$ python scripts/verify_symbols.py --force-manifest
=== Symbol verification ===
Source: IPA-derived manifest recon\verified_symbols.json (ipa sha256=a2291460e5c27234...)
Bridge literals: 7 classes, 37 selectors, 1 ivars
Required checks: 63 | verified classes=12 selectors=38 ivars=3
PASS: 100% verified (0 missing, 0 guessed) ...

$ python scripts/verify_symbols.py        # against the real IPA binaries
PASS (same 63 checks; ~47 s runtime)

$ python scripts/verify_objc_syntax.py
PASS: Verified 20 Objective-C files (10 module pairs).
```

## 8. Safety boundaries

* No Gemini API key is hardcoded or committed; `.env.local` stays gitignored.
* No IPA is committed to git; `dist/` and `*.ipa` are gitignored.
* The original IPA at `C:\Users\User\Downloads\Beegram.ipa` is never modified.
* Our dylib links only `/System/Library/…` and `/usr/lib/…` system libraries;
  CI enforces this with `otool -L`, `otool -D`, and `nm -u` checks.
* Launch produces zero popups, splash messages, toasts, banners, floating
  buttons, alerts, or "Injected"/"Loaded" dialogs.
