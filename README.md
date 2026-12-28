# IGReelsJordanSub (Standalone iOS Library)

Clean-slate, standalone Objective-C / UIKit library for automatic foreign-language short-video translation into natural everyday **Jordanian Arabic** subtitles using **Google Gemini Flash** (`thinkingBudget: 0`), plus an interactive iPhone 14 Pro Max UI preview and live latency benchmark script.

No third-party app hooks, no binary unpacking, and no IPA patching are included.

## Repository Structure

```text
C:\IGReelsJordanSub\
├── preview\
│   └── ui_preview.html              # Interactive 430×932 Reels + Settings (Dark/Light) preview
├── tests\
│   └── benchmark_gemini.py          # Zero-dependency live Gemini Flash audio benchmark
├── src\
│   ├── IGRSUBConfig.h/.m            # Thread-safe NSUserDefaults settings
│   ├── IGRSUBLogger.h/.m            # Ring-buffer diagnostics logger (silent by default)
│   ├── IGRSUBMediaExtractor.h/.m    # XXE-safe DASH XML audio parser + 6 MB bounded fetch + M4A export fallback
│   ├── IGRSUBGeminiClient.h/.m      # Single-shot inlineData Gemini Flash client + NSCache + key tester
│   ├── IGRSUBCaptionView.h/.m       # TikTok-grade RTL pill, 0.14s crossfade, drag + haptics, action sheet
│   ├── IGRSUBSyncController.h/.m    # ~12 Hz CADisplayLink (weak proxy) binary-search sync engine
│   ├── IGRSUBSettingsViewController.h/.m  # Dark/Light grouped UITableViewController + live preview banner
│   └── IGRSUBCoordinator.h/.m       # Public single-facade coordinator
├── scripts\
│   └── verify_objc_syntax.py        # Static checks for ARC, nullability, delimiters, imports, secrets
└── Makefile                         # ARM64 static library build (requires macOS + Xcode iOS SDK)
```

## 1. Interactive UI Preview

Open [`preview/ui_preview.html`](preview/ui_preview.html) directly in any browser to inspect:
- Exact `430×932` iPhone 14 Pro Max short-video frame with `IGRSUBCaptionView` (`rgba(12, 12, 14, 0.62)`, continuous `10pt` corners, forced RTL Semibold Arabic, `0.14s` crossfade demo).
- Interactive vertical drag-to-reposition (clamped above bottom metadata chrome), single-tap native action sheet, micro loading pill (`جاري الترجمة…`), and Arabic/music silent-skip mode.
- Safe Chrome Bounds guide overlay to verify zero overlap with metadata or action icons.
- Native `IGRSUBSettingsViewController` in both **Dark Mode** and **Light Mode** with live caption size preview (`صغير / وسط / كبير`).

## 2. Gemini Flash Zero-Thinking Benchmark

> **Security:** Read strictly from `$env:GEMINI_API_KEY` (never pass keys in URLs or commit them to code).

```powershell
$env:GEMINI_API_KEY = "YOUR_ROTATED_GEMINI_KEY"

# Compare gemini-3.5-flash-lite and gemini-3.5-flash on foreign + Arabic clips
python tests\benchmark_gemini.py `
  --foreign C:\path\to\english_clip.m4a `
  --arabic  C:\path\to\arabic_clip.m4a

# Optional music-only skip test
python tests\benchmark_gemini.py --music C:\path\to\music_only.m4a

# Dry-run payload & schema check without network access
python tests\benchmark_gemini.py --dry-run --foreign C:\path\to\english_clip.m4a
```

Checks verified automatically:
- `thoughtsTokenCount == 0` (`thinkingConfig.thinkingBudget = 0`)
- Response latency target (`<= 2500ms`)
- Strict JSON schema (`skip_reason`, `detected_language`, `cues`)
- Ascending non-overlapping cue timestamps and TikTok word pacing (`<= 9` words/cue)
- Empty cues on `already_arabic` and `no_speech`

## 3. Integrating the Standalone Objective-C Library

Add `src/*.h` and `src/*.m` to any iOS 13.0+ ARC target (or run `make` on macOS to build `build/libIGReelsJordanSub.a`) linking strictly against:
- `Foundation`
- `UIKit`
- `AVFoundation`
- `QuartzCore`

Example usage from a vertical video player view controller:

```objc
#import "IGRSUBCoordinator.h"

IGRSUBCoordinator *coordinator = [IGRSUBCoordinator sharedCoordinator];
[coordinator attachToContainerView:self.playerContainerView bottomInset:168.0];

[coordinator activateMediaID:item.mediaID
             dashManifestXML:item.dashManifestXML
                 fallbackURL:item.videoURL
         currentTimeProvider:^NSTimeInterval {
             return CMTimeGetSeconds(weakPlayer.currentTime);
         }];

// On cell reuse / disappearing:
[coordinator deactivateCurrentMedia];

// Open native Dark/Light settings sheet:
[coordinator presentSettingsFromViewController:self];
```

## Design & Safety Notes

- **Key Storage:** `IGRSUBConfig` stores settings in `NSUserDefaults` as requested; for high-sensitivity production apps, swap the `apiKey` getter/setter internals to Keychain Services without changing any callers.
- **No Private APIs:** Avoids undocumented `UIAlertAction` KVC keys for guaranteed iOS stability.
- **Zero Retain Cycles:** `CADisplayLink` uses `IGRSUBDisplayLinkProxy` (weak target), blocks use `__weak`/`__strong`, and `NSURLSession` instances are ephemeral and cleanly invalidated.
- **Verification Scope:** Windows lacks Xcode/Clang iOS SDK, so static syntax/ARC/import/nullability checks are verified locally via `python scripts/verify_objc_syntax.py`. Full ARM64 compilation should be run on macOS with `make`.
