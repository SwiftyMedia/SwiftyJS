# SwiftyJS

Headless JavaScript for iOS and macOS on JavaScriptCore. Runs YouTube's player.js without a WebView, so stream URLs are deciphered off the main thread.

iOS 17+ / macOS 13+, Swift 5.9+, Xcode 16+. No third-party dependencies.

## Install

```swift
.package(url: "https://github.com/SwiftyMedia/SwiftyJS.git", from: "0.0.1")
```

## Usage

```swift
import SwiftyJS

// One compile per player, shared across the app; hints are optional
let hints = PlayerHints(sig: "Ea(8,1544,INPUT)", nClass: "Ca", sts: 20788)
let program = try await PlayerProgramStore.shared.program(hash: hash, hints: hints) {
    // Only called when the player isn't compiled yet
    try await fetchPlayer(hash)
}
let url = try await program.signedURL(fromCipher: format.signatureCipher)
// URLs without a cipher still need their n rewritten
let direct = try await program.rewritingN(in: format.url)

// Compile the next player early, in the background
PlayerProgramStore.shared.prewarm(hash: nextHash) { try await fetchPlayer(nextHash) }

// Or run any JavaScript (sum is 6)
let runtime = try JSRuntime(options: .init(environment: .bare))
let sum = try await runtime.evaluate("[1, 2, 3].reduce((a, b) => a + b)").number
```

## API

- **`JSRuntime`**: one VM on its own serial queue, never the main thread.
  - Adds timers, `queueMicrotask`, `atob`/`btoa`, `TextEncoder`/`TextDecoder`, `crypto`, `performance` and `console`.
  - `.browser()` adds a headless page (`window`, `document`, `navigator`, storage, DOM stubs) with no layout or network.
  - `evaluateAsync` and `callAsync` wait for promises, with a timeout. `close()` ends any call still waiting.
  - Values come back as `Sendable` `JSSnapshot`s. Cycles become `undefined`; over a million values throws `.tooLarge`.
  - Work runs at `Options.qos`. `raisePriority(to:)` raises it, including work already queued.
- **`PlayerProgram`**: one compiled player.
  - Methods: `decipherSignature`, `transformN`, batch `solve`, `signedURL(fromCipher:)` and `rewritingN(in:)`. Results are memoised.
  - `report` says what it found and whether each part came from a hint, a landmark or discovery.
  - `rehinted(_:)` tries new hints in the same runtime without reloading the player.
- **`PlayerProgramStore`**: runs one compile per hash, at the caller's priority. `prewarm` runs at utility priority.
  - Keeps the player in use loaded. Drops older ones after 30 s unused (`retireAfter`), beyond `keep` (2), or on a memory warning.
  - Remembers a broken or stuck player for a cooldown (60 s). A slow download isn't remembered.
  - Optional: `hintCacheDirectory` and `prepareRuntime()`.
  - `executionTimeLimit` calls a private JavaScriptCore function, so it's compiled in only with `SWIFTYJS_EXECUTION_TIME_LIMIT=1`.
- **`PlayerLandmarks`**: reads the signature call, the `n` class and `signatureTimestamp` from the source without running it.
- **`SwiftyJS.logHandler`**: receives console output and diagnostics. Without one, logs go to `os.Logger`.

## How compile works

The player loads whole in a browser-shaped page. One hook is added to its IIFE: a direct `eval` in player scope. Hints are applied after load, so a stale hint can't break loading.

For the signature and for `n`, SwiftyJS tries the hint, then the landmark from the source. For `n` only, it then probes the player's URL classes.

A candidate is used only if it passes a self-check:
- A signature must come back changed, built only from the input's characters.
- `n` must come back as a different `[A-Za-z0-9_-]` token.

With no hints, the results match Swiphie's live-validated registry on the 8 most recent players.

## Performance

**On an M-series Mac, with the current player (3.1 MB):**
- Compiling takes 60–100 ms.
- A compiled player holds about 11 MB.
- An uncached `n` takes about 0.15 ms.
- For comparison, the hidden WebView took 300–470 ms to start and about 3 ms per call.

**In Trop on an iPhone 17 (median, WEB_REMIX):**

| | WebView | SwiftyJS |
|---|---|---|
| First song: resolve | 1442 ms | 664 ms (−54%) |
| First song: time to audio | 1740 ms | 940 ms (−46%) |
| Later songs: resolve | 397 ms | 388 ms |

The gain is at start-up. Once warm, both decipher at the same speed.

These numbers cover SwiftyTube's whole update, which also starts PoToken minting earlier. SwiftyJS's share wasn't measured on its own.

**In Topi on an iPhone 17 simulator (median, VISIONOS):**

| | WebView | SwiftyJS |
|---|---|---|
| First video: resolve | 406 ms | 381 ms |
| First video: time to video | 996 ms | 716 ms (−28%) |
| Later videos: resolve | 162 ms | 160 ms |

The gain is in how soon the first video starts, and how evenly: first videos took 534–1565 ms with SwiftyJS, against 623–6489 ms with the WebView. Resolve times match, since Topi's clients return direct URLs.

The two builds differ only in the cipher engine.

## Not covered

BotGuard / PoToken: `GenerateIT` withholds the integrity token from a headless page, so SwiftyTube mints PoTokens in a WKWebView.

## Development

```sh
# Offline tests
swift test

# Against real players from youtube.com
SWIFTYJS_LIVE=1 swift test --filter Live

# With executionTimeLimit compiled in
SWIFTYJS_EXECUTION_TIME_LIMIT=1 swift test

# Lint; also runs in the Xcode build (SKIP_SWIFTLINT=YES skips it)
swiftlint lint --config .swiftlint.yml
```

## License

[GPLv3](LICENSE.txt). Not affiliated with, endorsed, or sponsored by Google or YouTube.
