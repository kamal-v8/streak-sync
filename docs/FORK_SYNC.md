# LAN Sync & Upstream Update Guide

This fork adds direct peer-to-peer **LAN Sync** on top of Streak's existing `FolderSync` / `LocalStore` merge engine so your phone and laptop on the same network (Wi-Fi, hotspot, or Tailscale/VPN) can sync automatically without cloud accounts or extra servers.

## How LAN Sync Works

1. Open **Settings -> Data -> LAN Sync** on both devices (for example, your Android phone and your laptop).
2. Turn on **Enable LAN Sync** on both devices.
3. Match the **Pairing code** between the two devices (edit the code on one device to match the other, or copy & paste it).
4. Keep both devices on the same network:
   - Devices automatically discover each other over UDP (`47833`) and sync over authenticated HTTP (`47832`).
   - If your Wi-Fi router blocks UDP broadcast (or you are using Tailscale/VPN), enter the other device's IP address in the **Device IP** box once to pair them.
5. Changes sync automatically a few seconds after edits, every minute while active, and on app resume/pause, or anytime via **Sync now**.

### Security Model

- All HTTP endpoints (`/v1/info`, `/v1/sync`, `/v1/file`) and UDP discovery beacons require HMAC-SHA256 signatures derived from your shared Pairing code, with a 5-minute timestamp window.
- Media attachments (`covers`, `journey`, `todos`, `focus`) are transferred only for validated relative paths (`streak-sync-file:<folder>/<file>`), blocking directory traversal.
- Android uses `android:networkSecurityConfig="@xml/network_security_config"` so local LAN IP connections (`192.168.x.x`, `10.x.x.x`, `100.x.x.x`) work on Android 9+.

## Updating From Upstream (`InlitX/streak`)

Remotes are configured so `origin` is your fork (`kamal-v8/streak-sync`) and `upstream` is `InlitX/streak`:

```bash
git fetch upstream
git checkout feat/lan-sync
git merge upstream/main
```

All custom LAN sync code is isolated to minimize merge conflicts:

- **New self-contained files**:
  - `lib/services/lan_sync_protocol.dart`
  - `lib/services/lan_sync.dart`
  - `lib/features/sync/lan_sync_sheet.dart`
  - `android/app/src/main/res/xml/network_security_config.xml`
  - `test/lan_sync_test.dart`
  - `docs/FORK_SYNC.md`
- **Minimal upstream hooks**:
  - `android/app/src/main/AndroidManifest.xml` (network permissions + `networkSecurityConfig` + `Streak+` label)
  - `android/app/src/main/kotlin/com/streak/app/MainActivity.kt` (`WifiManager.MulticastLock` handler `"setMulticastLock"` for Android UDP discovery)
  - `ios/Runner/Info.plist` (`NSLocalNetworkUsageDescription`)
  - `lib/core/database/local_store.dart` (`_tracking` flag)
  - `lib/services/backup_service.dart` (`snapshotPayload` + `allowEmpty`)
  - `lib/services/folder_sync.dart` (`_fullSync` + `absorbRemote`)
  - `lib/services/auto_sync.dart` (`LanSyncService.instance.notifyLocalChange()`)
  - `lib/services/notification_service.dart` (`Streak+` Windows app name)
  - `lib/main.dart` (home-screen widget sync hook in `widgetActionEntrypoint`)
  - `lib/app/home_shell.dart` (`LanSyncService` lifecycle hooks)
  - `lib/features/onboarding/pages/onboarding_page.dart` (`Streak+` welcome title)
  - `lib/features/settings/settings_actions.dart`, `widgets/support_thanks.dart`, `pages/about_page.dart`, and `pages/*settings_page.dart` (one LAN Sync row in Data section, `Streak+` branding/version, `John Doe` empty default profile, and fork + upstream `@InlitX` credits)
  - `.github/workflows/build-apk.yml` (tag-triggered release + debug signing fallback when keystore secrets are unset)
  - Branding (`Streak+` name, `com.streak.plus` Android `applicationId`, teal/`+` icons in `assets/` + `android/` + `windows/`, `README.md` Obtainium badge, `pubspec.yaml` versionCode, and `"Based on Streak by InlitX"` in `lib/features/settings/pages/about_page.dart`)

If a future upstream update modifies `settings_page.dart`, `home_shell.dart`, or `AndroidManifest.xml`, resolve the conflict by keeping upstream's changes plus the single LAN Sync row/hook.
