# Wetar Release, Store Privacy & Cross-Platform CI Guide

## 1. Application and Bundle Identifiers

Android builds use `com.dandan`. iOS and macOS builds use `com.wetar`. Confirm the identifiers registered to the distribution account before the first store release. Changing the identifier creates a separate installation, with its own library and settings. If a different identifier is required, update these locations:
1. **Android**:
   - Change `applicationId` in `android/app/build.gradle.kts` and `android:targetPackage` in `android/app/src/main/res/xml/shortcuts.xml`.
   - Change `namespace`, the Kotlin package, and `android:targetClass` together if renaming the native code package. The file provider authority follows `applicationId` automatically.
2. **macOS**:
   - `macos/Runner/Configs/AppInfo.xcconfig` -> `PRODUCT_BUNDLE_IDENTIFIER`
3. **iOS**:
   - `ios/Runner.xcodeproj/project.pbxproj` -> `PRODUCT_BUNDLE_IDENTIFIER` (`Runner` and `RunnerTests`)
4. *(Optional)* MethodChannel namespace in `WetarPlatformChannel`, `WetarPlatformPlugin.kt`, `MainFlutterWindow.swift`, and `AppDelegate.swift` (internal to the app process; safe to keep or rename together).

---

## 2. Android Release Signing, Shrinking & Google Play Data Safety

### Keystore Setup
1. Generate an upload keystore (keep outside git):
   ```bash
   keytool -genkey -v -keystore ~/wetar-upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
   ```
2. Create `android/key.properties` with the four values below. Gradle reads it automatically. The properties file and keystore are kept outside version control.

   ```properties
   storeFile=/absolute/path/to/wetar-upload.jks
   storePassword=your-store-password
   keyAlias=upload
   keyPassword=your-key-password
   ```
3. Build obfuscated App Bundle & split APKs with symbol maps:
   ```bash
   flutter build appbundle --release --obfuscate --split-debug-info=build/symbols/android
   flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/symbols/android
   ```
4. Verify **zero network permissions** before every Play Store upload:
   ```bash
   aapt2 dump permissions build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
   ```
   Expected: **no** `android.permission.INTERNET`, `ACCESS_NETWORK_STATE`, or `ACCESS_WIFI_STATE`.

### Installable APK for local testing

```bash
WETAR_ALLOW_DEBUG_SIGNING=true flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

The debug signing opt-in produces a sideload build when an upload keystore is absent. Android updates installed builds signed with the same key. Use the original signing key to preserve an existing installation and its data.

### Google Play Console — Data Safety Answers
- **Does your app collect or share any of the required user data types?** -> **No**
- **Permissions justification**: `READ_MEDIA_AUDIO` (API 33+) / `READ_EXTERNAL_STORAGE` (API <= 32) is used solely on-device to index and play audio files inside folders explicitly chosen by the user; `FOREGROUND_SERVICE_MEDIA_PLAYBACK` keeps local audio playing when the screen is off.

---

## 3. Apple Developer Setup (iOS App Store, TestFlight & Mac App Store)

### Provisioning & Capabilities
1. Enroll in the **Apple Developer Program** and register the App ID (`com.wetar`) for **iOS** and **macOS**.
2. **iOS Capabilities**:
   - Background Modes -> **Audio, AirPlay, and Picture in Picture** (`UIBackgroundModes = [audio]` in `ios/Runner/Info.plist`).
   - Supports Document Browser / Files app sharing (`UIFileSharingEnabled = true`, `LSSupportsOpeningDocumentsInPlace = true`).
3. **macOS Capabilities (`macos/Runner/Release.entitlements`)**:
   - `com.apple.security.app-sandbox = true`
   - `com.apple.security.files.user-selected.read-write = true`
   - `com.apple.security.files.bookmarks.app-scope = true`
   - **No** `com.apple.security.network.client` or `com.apple.security.network.server`!
   - *Mac App Store Review Note*: Explain that `bookmarks.app-scope` persists read access to the user's chosen music folders across app restarts so their offline music library does not need re-picking on every launch.
4. **App Store Connect — Privacy Nutrition Labels & `PrivacyInfo.xcprivacy`**:
   - **Data Collection**: Select **"No, we do not collect data from this app"** (`Data Not Collected`).
   - `ios/Runner/PrivacyInfo.xcprivacy` is bundled in `Runner.app` declaring `NSPrivacyTracking = false`, zero collected data types, and Required Reason APIs (`CA92.1` UserDefaults, `C617.1` FileTimestamp for incremental folder scan mtimes, `E174.1` DiskSpace, `35F9.1` SystemBootTime).

---

## 4. Automated Verification

[Wetar verification](../.github/workflows/ci.yml) runs for pushes and pull requests. It uses Flutter 3.50.0 to check formatting, generated translations, static analysis and tests. The Android job verifies the APK signature, ZIP alignment, and absence of network permissions. The Apple job verifies the macOS signature and entitlements, and checks the privacy manifest in the unsigned iOS build.

The workflow produces a test APK and a locally signed macOS ZIP. Store distribution uses the account's upload key or Apple signing and provisioning setup. Run the [device QA checklist](manual_qa_checklist.md) against the signed build before distributing it.

## 5. Backup and Moving to Another Device

Use **Settings → Backup** to export a JSON backup. It carries appearance and playback settings, playlists, favorites, listening history, and equalizer presets. Restoring an earlier JSON backup merges playlist entries and preserves local song attachments. On a new device, select music folders through the system picker to grant access and re-add any custom files from their original sources. Song and playlist references are matched by their existing track identifiers, so keeping the original folder paths where possible helps tracks link back automatically.
