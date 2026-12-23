# Rex

Work in progress. Rex is a set of clients for watching and answering terminal coding agents (Claude
Code, Codex, Antigravity and plain shells) from a phone, a tablet or a second Mac. The agents keep
running in terminal sessions on your Mac; a small companion daemon, `rex-bridge`, exposes them over
loopback or your Tailscale tailnet, and the apps show which agents are working, which are waiting
on you, and let you answer a prompt, type into the terminal, read the transcript or attach a file.

The terminal side comes from two backends the bridge talks to: [Rex
Server](https://www.superlogical.com/rex/) and Herdr (`hc`). Voice (Bosun, over LiveKit) is
optional.

This is a personal project published as it is. It is built for one person's setup first, it moves
fast, and some parts are much further along than others.

## What works today

| Part                              | State                                                                                                                                                |
| --------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `bridge/` (Bun, TypeScript)       | Used daily. Rex and Herdr backends, guarded send, prompt cards, transcripts, git diffs, file upload, demo mode.                                      |
| `android/` (Kotlin, Compose)      | The main client, used daily on a Pixel. Roster, terminal, prompt answering, notifications and a prompt watch service, share-to-session, Bosun voice. |
| `ios/` (SwiftUI, iPhone and iPad) | Builds and runs against the bridge; follows Android a step behind. Direct Rex mode is switched off pending a protocol migration.                     |
| `macos/` (SwiftUI)                | A desktop cockpit over the same bridge. Less exercised than the phone apps.                                                                          |
| `shared/RexCore`                  | Swift package shared by iOS and macOS: models, transports, terminal emulation, fixtures.                                                             |

Rough or unverified:

- Setup assumes macOS, Tailscale Serve in front of the bridge, and an owner login check through
  Tailscale identity headers. Nothing else has been tried.
- The Direct Rex transport (straight to Rex Server's tsnet endpoint, no bridge) exists on Android
  and iOS but lags the bridge path.
- Bosun voice depends on a separate voice service that is not part of this repository.
- Docs in `docs/` describe intent as much as the current state; the code and tests are the truth.

## At the terminal

[Herd](https://github.com/nathanmauro/herd) gives you a command-line view of the same Rex and
Herdr sessions. Try `herd overview` on the Mac. The apps talk to their bridge directly, so
you can use either project on its own.

[Salvo](https://github.com/nathanmauro/salvo) maps those sessions as a solar system.
The [Agent Field Manual](https://github.com/nathanmauro/agent-field-manual) covers the
workflows behind the tools, including how I route requests between sessions.

## Layout

```text
bridge/   rex-bridge daemon (no npm dependencies), port 7460
android/  Android app
ios/      iPhone and iPad app
macos/    macOS app
shared/   RexCore Swift package, golden demo fixtures, wire test vectors
docs/     architecture, protocol and design tokens
```

## Building

### Bridge

Needs [Bun](https://bun.sh).

```bash
# Demo mode: serves shared/fixtures, never touches a live session
bun run --cwd bridge src/index.ts --demo --port 7460

# Live mode on loopback only
bun run --cwd bridge src/index.ts --port 7460

# Reachable from your tailnet (put Tailscale Serve in front of 127.0.0.1:7460)
bun run --cwd bridge src/index.ts --port 7460 \
  --owner you@example.com \
  --allowed-hosts my-mac.example.ts.net:8460 \
  --tailnet-url https://my-mac.example.ts.net:8460

bun test --cwd bridge
```

With no `--allowed-hosts` the bridge accepts loopback clients only. `bun run --cwd bridge
src/index.ts --help` lists every flag; each has a `REX_BRIDGE_*` environment variable too.
`bridge/scripts/svc-up.sh` is an example of running it as a service.

### Android

Needs JDK 17 and the Android SDK.

```bash
cp android/local.properties.example android/local.properties   # then edit
./android/gradlew -p android testDebugUnitTest assembleDebug
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
```

`android/local.properties` (gitignored) holds `sdk.dir` and, optionally, `rex.bridgeUrl`,
`rex.directRexUrl`, `rex.bosunUrl` and `rex.sessionCwd`. Those are compiled in as defaults that
prefill Settings. Without them the app starts with no host and asks for a bridge URL.

To try it without a bridge, launch the demo:

```bash
adb shell am start -n dev.nathan.rex/.MainActivity --ez rex_demo true
```

### iOS and iPadOS

Needs Xcode with an iOS simulator runtime.

```bash
cp ios/Config/Local.xcconfig.example ios/Config/Local.xcconfig   # optional, then edit
xcodebuild -project ios/RexApp.xcodeproj -scheme RexApp \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

`ios/Config/Local.xcconfig` (gitignored) sets `DEVELOPMENT_TEAM` for device builds and,
optionally, `REX_DEFAULT_BRIDGE_URL` and `REX_DEFAULT_DIRECT_REX_URL`, which reach the app through
Info.plist. Simulator builds need none of it.

Demo launch: `xcrun simctl launch booted dev.nathan.rex -rex-demo`.

### macOS

```bash
xcodebuild -project macos/RexMac.xcodeproj -scheme RexMac build
```

Builds ad-hoc signed by default. A gitignored `macos/Local.xcconfig` can set `DEVELOPMENT_TEAM`
and `CODE_SIGN_IDENTITY = Apple Development` (see `macos/RexMac/Resources/Base.xcconfig`).

### Shared Swift package

```bash
swift test --package-path shared/RexCore
```

`shared/fixtures/` is the canonical copy of the demo fixtures. `shared/RexCore/Sources/RexFixtures/
Fixtures/` must stay byte-identical to it (a test checks); copy files across after editing.

## Licence

MIT. See [LICENSE](LICENSE).

The Android app bundles the [Figtree](https://github.com/erikdkennedy/figtree) typeface
(`android/app/src/main/res/font/figtree.ttf`), copyright The Figtree Project Authors, under the
SIL Open Font License 1.1. Its licence is in
[android/licenses/Figtree-OFL.txt](android/licenses/Figtree-OFL.txt).
