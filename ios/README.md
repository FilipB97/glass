# Glass for iPhone and iPad

SwiftUI on top; underneath, the same native viewer as the Mac, Windows and Android apps
(`crates/glass-host/src/viewer`), compiled into a library by `crates/glass-ios`. Video goes from the
network to VideoToolbox to the screen without being copied. iOS 26 or newer (iPhone 14 and later all run it).

```sh
brew install xcodegen
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
GLASS_TEAM=<your team id> xcodegen && open Glass.xcodeproj
./e2e.sh                    # its tests, and a session with a fake computer, in a simulator
```

For iPhone Duo, build with Xcode 27.1 or newer: only then does iOS give an app the whole of its
displays, and say where it's folded. To see a layout without the device, a debug build on a 13-inch
iPad takes `-GlassCanvas 951x669`, `-GlassEdges 12,0,20,60` (the strip at the side where the Duo
keeps controls), `-GlassFold vertical` (like a book; `horizontal` with 669x951, like a laptop) and
`-GlassDemo YES`.

**Your own accounts server** (`glass config relay`): set `GLASS_BASE` in `project.yml`.

**Passkeys in the app** need the site to name the app in `/.well-known/apple-app-site-association`
(`site/src/ios.js`). Any other build uses them on the website, in a sheet.

**Notifications** come through the site (`site/src/push.js`), which holds the key Apple takes them
with: only builds signed as the app that key is for get them. Computers encrypt them (Web Push),
and `GlassNotifications`, an extension, opens them before they're shown. Without Apple or a site,
debug builds take `-GlassPushToken <hex>` and `-GlassPushSite http://…`. For the site: `wrangler
secret put` APNS_KEY (the .p8 file), APNS_KEY_ID and PUSH_SECRET (`openssl rand -hex 32`); your own
app also needs APNS_TOPIC and APNS_TEAM.

**Outside its window** (widgets, the share sheet, Siri, Control Centre) the app and its extensions
share a folder, the app group `group.dev.glassdesk.app`. For a build of your own, change that name in
`Outside/Shared.swift`, `Tools/Notifications/Shared/Mailbox.swift` and the four `.entitlements`; without the group the app itself works as ever.

| Where | What |
|---|---|
| `Model/Computers.swift` | One list out of the tailnet, the account, this Wi-Fi and links |
| `Model/HomeModel.swift`, `Home/` | The first screen, signing in |
| `Model/Portraits.swift`, `Home/DeviceArt.swift` | What each computer looks like: a Mac sends its own picture, others are drawn |
| `Session/Arrangement.swift` | Where everything goes, for any size and fold |
| `Session/Gestures.swift`, `Viewport.swift` | Fingers, zoom |
| `Session/ScreenView.swift` | The picture, the pointer, the trackpad |
| `Tools/Terminal/` | A shell: xterm.js draws it (`shell.js`, in a page with no network), the keyboard, scrolling and selecting are iOS's own. And the computer's web ports |
| `Outside/` | What's kept for the widgets, what was shared on its way to a computer, opening one from Siri |
| `../GlassWidgets/`, `../GlassShare/` | The widgets and the control; the share sheet, which leaves the sending to the app |
| `Tools/Input/` | Pencil, drawing, their own shortcuts and keys, real keyboards, games |
| `Tools/Files/` | The computer's files, what's on their way, and the two clipboards |
| `Tools/Displays/` | Which displays or window are shown, this screen as one of the computer's, low data |
| `Tools/Hardware/` | What the computer is made of, what's plugged in, and what's wrong |
| `Tools/Dictation/` | Hold, speak, let go: words made on this device and typed on the computer |
| `Home/Waking.swift` | Waking a computer: its others do it, iOS keeps the broadcast it takes to itself |
| `Tools/Computer/` | Restart, update, privacy, recording, the console; company sign-in |
| `Native/Native.swift` ↔ `crates/glass-ios/src/ffi.rs` | The border between the two |
