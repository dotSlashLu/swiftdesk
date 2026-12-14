# SwiftDesk for iPhone and iPad

The preview runs on iOS and iPadOS 17 or later. It connects to a SwiftDesk Mac over Direct IP and supports touch, pointer input, hardware keyboards and the system software keyboard.

## Connect to a Mac

1. On the Mac, enable **Direct IP Access** in **SwiftDesk → Settings → Network**. Check that SwiftDesk has Screen Recording and Accessibility permissions.
2. Open SwiftDesk on the iPhone or iPad and enter the Mac’s IP address or local hostname and its connection password. SwiftDesk uses port `21118` by default. For a different port, enter an address such as `192.168.1.10:21120`. An iPad simulator running on the host Mac can use `127.0.0.1`.
3. Tap **Connect**. Allow local network access if iOS prompts for it.

Direct IP uses a password challenge over unencrypted TCP. Use a trusted local network or an encrypted VPN.

Tap a control to click, press and hold to right-click, or drag with one finger. Scroll with two fingers at the default zoom. Pinch to zoom and drag with two fingers to pan.

Choose **Displays → Fit to Window** to switch to a Mac virtual display that follows the viewer as you rotate or resize it. Select a physical display from the same menu to return. In the simulator, Fit requires the companion Mac build and leaves the Mac’s physical displays active.

When the Mac reports an editable field position through Accessibility, a touch on that field opens the iPad keyboard and shifts the desktop at its current scale. The floating keyboard can move the desktop sideways. If the Mac can't report a field position, tap the field and use the keyboard button so SwiftDesk can keep the tap position visible. The keyboard toolbar has Escape, Tab, arrows and Done.

## Build the preview

Install Xcode, XcodeGen and a Rust toolchain. From the repository root, add the two Apple targets and build the app.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
bash mobile/build-app.sh iphonesimulator
xcrun simctl install IPAD_SIMULATOR_UDID build/mobile/ClientDerivedData/Build/Products/Release-iphonesimulator/SwiftDesk.app
xcrun simctl launch IPAD_SIMULATOR_UDID com.swiftdesk.mobile
```

For a device build, pass your team’s Xcode settings and use its existing development provisioning.

```sh
bash mobile/build-app.sh iphoneos CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=YOUR_TEAM_ID
```

The corresponding Mac host, including Accessibility focus reporting, builds with `make build`.

## Verify the keyboard and input

On macOS, install Homebrew’s `ffmpeg` and `libvpx`, boot an iPad simulator and enable its software keyboard. The test sends a VP9 desktop over a local connection and verifies keyboard avoidance, remote input, Fit on rotation, and switching back to a physical display.

```sh
bash mobile/test-client.sh IPAD_SIMULATOR_UDID
```

The earlier `mobile/project.yml` probe remains available for testing input method composition independently. Its Pinyin test expects the simulator’s Simplified Chinese Pinyin keyboard.
```sh
xcodegen generate --spec mobile/project.yml --project build/mobile
xcodebuild -project build/mobile/SwiftDeskMobileProbe.xcodeproj \
  -scheme SwiftDeskMobileProbe -destination 'platform=iOS Simulator,id=IPAD_SIMULATOR_UDID' \
  -derivedDataPath build/mobile/DerivedData -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```
