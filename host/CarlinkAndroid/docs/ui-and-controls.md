# UI, controls and input

## Structure

| Element | Source | Behavior |
|---|---|---|
| `CarlinkApp` | `MainActivity.kt` | `MainScreen` is always composed (disposing it would destroy the Surface under a running `MediaCodec`). The dashboard is drawn over it whenever video is not on screen |
| `MainScreen` | `ui/MainScreen.kt` | Projection layer: `SurfaceView` laid out to `DisplayProfile.surfaceInsets`, touch handling, manager binding, wireless pairing-code dialog (`CT_PAIR_CONFIRM` 1/0; box cancels after its own timeout) |
| Dashboard | `ui/SettingsScreen.kt` | Status card, actions, known-devices list, version. Always dark (`ui/theme/Theme.kt` has no light scheme; `isSystemInDarkTheme` only drives night mode) |
| Layout classes | `settings/DashboardLayout.kt` | PORTRAIT: aspect < 1, content aspect < 1, or content width < 600 dp (single scrolling column). LANDSCAPE: panel aspect >= 1.6 and content width >= 840 dp. BOXY: otherwise |
| Popups | `settings/ControlDialogs.kt`, `DashboardModals.kt` | One modal at a time; dismiss returns to the popup it came from |

Dashboard lifts when `projecting` is true: `STREAMING`, or `DEVICE_CONNECTED` with `videoFramesRendered() > 0`.

Back key: `BackHandler` is enabled only while a hidden projection can be returned to; otherwise Back keeps its default.

## Dashboard actions

| Control | Effect |
|---|---|
| Return to CarPlay / Return to Android Auto | Shown over a live session whose projection was dismissed. CarPlay: `recoverVideoFromOverlay()` (codec flush, keyframe request, 750 ms watchdog). Android Auto: unsolicited video focus PROJECTED |
| Adapter | Popup, below |
| App Control | Popup, below |
| Reset Connection | Confirm, then `CarlinkManager.cleanSlateReset()`; label reads "Resetting..." while in flight; re-taps ignored |

Adapter popup:

| Item | Sends |
|---|---|
| Disconnect Phone | Nothing. Disabled with "Requires adapter firmware support" (`OcbmClient.supportsPhoneDisconnect` is `false`; OCBM defines no phone-disconnect verb) |
| Restart Wireless | Confirm, then `MGMT_RESTART_WIRELESS` |
| Reboot Adapter | Confirm, then `MGMT_REBOOT` (`rebootAdapter()`) |
| Disconnect Adapter | Confirm, then `CarlinkManager.disconnect()` (stop under the lifecycle mutex) |

App Control popup:

| Item | Effect |
|---|---|
| Display Mode | Dialog with live preview; "Apply & Restart" persists the mode and calls `MainActivity.reinitialize()`, rebuilding the session including a live phone session |
| Safe Area | Offered only in Fullscreen on a panel with cutout, waterfall edges or rounded corners and an unscaled stream (`customSafeAreaAllowed`) |
| Reset Decoder | `resetVideoDecoder()` |
| Close App | Confirm, `disconnect()`, then `finishAffinity()` |

## Display modes

`DisplayModePreference` (persisted integers; never renumber):

| Value | Mode | Dialog label | Bars hidden |
|---|---|---|---|
| 0 | `SYSTEM_UI_VISIBLE` | System UI | none |
| 1 | `STATUS_BAR_HIDDEN` | Hide Status | status bar |
| 2 | `FULLSCREEN_IMMERSIVE` | Fullscreen | both |
| 3 | `NAV_BAR_HIDDEN` | Hide Dock | navigation bar |

The bars a mode leaves visible are subtracted from the window to give the content area (see [architecture.md](architecture.md)). Applying a mode, or a change of geometry or bar insets in `onConfigurationChanged`, rebuilds the session (about 30 s to recover in both test environments, about 22 s of it the phone re-linking; [test-results.md](test-results.md)).

## Safe area editor

Full-screen editor over the panel (cutout bands, detected safe area, user safe area). Per-edge offsets move only inward from the detected ones, stay even, stay inside the panel and above the panel floor. Fine step 2 px, coarse step 20 px. Stored per panel size (`SafeAreaPreference`); ignored in any display mode other than Fullscreen and when illegal. "Apply & Restart" rebuilds the session. There is no mid-session safe-area update.

## Clean-slate reset (`CleanSlateReset`)

| Step | Action |
|---|---|
| 1 | `CT_STOP`, close the OCBM client, release the USB interface |
| 2 | Rotate the host instance nonce |
| 3 | Wait `BOX_TEARDOWN_SETTLE_MS` = 6000 ms. The box reports no "teardown finished" event; the value is derived in the class KDoc from the box supervisor's timing (1 s poll + 4 s settle + 1 s margin) |
| 4 | Reclaim USB, `CT_HELLO` with the new nonce, `CT_SUBSCRIBE` |

Stage text: "Resetting...", "Waiting for adapter...", "Reconnecting...". Single-flight.

## Management verbs (CH_MGMT)

| Verb | Id | App use |
|---|---|---|
| `MGMT_GET_INFO` | 0x01 | Bonded-device poll (`MGMT_INFO` JSON; `devices` is an array of MAC strings) |
| `MGMT_REBOOT` | 0x02 | Reboot Adapter |
| `MGMT_FORGET_ALL` | 0x03 | Defined; not sent |
| `MGMT_FORGET_DEVICE` | 0x04 | Remove on a bonded device (payload: ASCII MAC) |
| `MGMT_RESTART_WIRELESS` | 0x05 | Restart Wireless |
| `MGMT_ENTER_NCM` | 0x06 | Defined; not sent |

`mgmtAction` and `mgmtGetInfo` clear the shared response queue without a lock, so two concurrent MGMT calls can consume each other's ACK. ACK correlation is by echoed verb byte only. Proposed verbs not yet in the protocol: [`../../../docs/ocbm/00_PROTOCOL.md`](../../../docs/ocbm/00_PROTOCOL.md).

## Phone-initiated host UI (`requestUI`)

The CarPlay home screen carries a tile from the `oemIconConfig` the app pushed. Pressing it makes the phone POST `requestUI`, which arrives on `CH_METADATA` as `META_CMD` (binary plist), is decoded by `BinaryPlist`, and calls `onHostUIPressed`: the dashboard shows over the running session with a blurred frozen frame (`SurfaceSnapshot`). Return or Back re-shows the projection.

## Voice

| Route | Code | Wire |
|---|---|---|
| Activity key | `MainActivity.onKeyDown` with `VoiceKeys.triggers` (VOICE_ASSIST, ASSIST, SEARCH; first DOWN) | `CMD_SIRI_DOWN` then `CMD_SIRI_UP` on `CH_INPUT` (`sendSiriPress`) |
| Assistant role | `CarlinkVoiceInteractionService`, session service and `CarlinkRecognitionService`; inert until the user selects the app as digital assistant | Same pair |
| MediaSession | `MediaKeyDecoder`: HEADSETHOOK long press or VOICE_ASSIST -> `onVoiceAssist` | Same pair |
| Touch | Long press on the CarPlay dock button forwarded as touch; the phone times the hold | `INPUT_TOUCH` |

While the app holds the assistant role, the platform `SpeechRecognizer` resolves to the app's stub service. Device verification of each route on a GM unit: unverified in the 2026-12-06 session.

## Media keys

`MediaKeyDecoder` (decoder state machine unit-tested in `MediaKeyDecoderTest`): PLAY, PAUSE/STOP, PLAY_PAUSE (dedicated toggle), NEXT, PREVIOUS -> `INPUT_MEDIA_BTN`; HEADSETHOOK short press answers a ringing call, otherwise toggles, and never hangs up.

## Drive state, calls, navigation focus

| Feature | Behavior |
|---|---|
| Limited UI | `DriveStateMonitor` listens to `CarUxRestrictionsManager` (no permission needed); `requiresDistractionOptimization` -> `CMD_LIMITED_UI_ON/OFF`. Both the runtime switch and the pushed `limitedUIConfig` are required for the phone to restrict elements. Android Auto receives the driving-status mask instead |
| Call card | `CallNotificationHost` posts a `Notification.CallStyle` card (channel `carlink_calls`) from `callState` metadata; Answer -> `TEL_ANSWER`, Decline/Hang up -> `TEL_END`. Uses a full-screen intent (`USE_FULL_SCREEN_INTENT`). Unit-tested with Robolectric; not verified on a device |
| Navigation focus | `AppFocusClaimer` requests `CarAppFocusManager` NAVIGATION focus while `routeGuidanceState != 0`; released at 0 and on teardown. Not verified end to end |
| Call audio | Focus follows audio arrival on the CALL sink, not `callState` metadata |
