# Google Messages on Android

The dedicated `DroidBridge_API37` AVD on `emulator-5582` ran Google Messages `messages.android_20261013_00_RC00.phone_dynamic` with the default SMS role. The provider came from a locally built `com.sloopworks.droidally.dev` APK. `DroidBridge_API35` on `emulator-5580` also returned the provider capability receipt and was handed to the separate rich-editor verification.

The Android system accepted the 128 × 96 [PNG fixture](android-message-probe.png) as a typed, sensitive clipboard image. Google Messages interpreted `KEYCODE_PASTE` and Control–V as an attachment attempt in a focused composition on display 0. Its own native camera attachment control produced the same **Attachments are not supported in this conversation** dialog in the received-message thread. No attachment was created in this Google Messages environment. No outgoing message or attachment was sent.

## Executed checks

| Check | Result |
|---|---|
| `adb -s emulator-5582 emu avd name` | `DroidBridge_API37` |
| `adb -s emulator-5582 shell cmd role get-role-holders android.app.role.SMS` | `com.google.android.apps.messaging` |
| `adb -s emulator-5582 shell content call --uri content://com.sloopworks.droidally.dev.clipboard-command --method status` | `Result: Bundle[{droidally_clipboard=ready}]` |
| `adb -s emulator-5582 shell -T content write --uri content://com.sloopworks.droidally.dev.clipboard-command/stage/<token> < android-message-probe.png` | Completed with exit status 0 |
| `adb -s emulator-5582 shell content call --uri content://com.sloopworks.droidally.dev.clipboard-command --method publish --arg <token>:343:43cdf4b36f758253ea334f2dde5d3c891508dd1c60deb0361cfda40b9d500f2a` | `Result: Bundle[{droidally_clipboard=published}]` |
| `adb -s emulator-5582 shell content call --uri content://com.sloopworks.droidally.dev.clipboard-command --method discard --arg <token>` | `Result: Bundle[{droidally_clipboard=already_published}]` |
| `adb -s emulator-5582 shell input -d 0 keyevent KEYCODE_PASTE` | [Messages rejected the attachment in this conversation](google-messages-keycode-paste.png) |
| `adb -s emulator-5582 shell input -d 0 keycombination KEYCODE_CTRL_LEFT KEYCODE_V` | [Same Messages dialog](google-messages-control-v.json) |
| `adb -s emulator-5582 emu sms send 6505550100 'DroidAlly local clipboard probe'` | `OK`. The local emulator console injected an inbound SMS and Messages displayed it. |
| `adb -s emulator-5582 shell input -d 0 keyevent KEYCODE_PASTE` in the received thread | [Same Messages dialog](google-messages-received-thread-paste.json) |
| `android input tap 'desc=/^Show attach media screen$/' --device=emulator-5582` | [Native gallery and camera panel opened](google-messages-native-gallery.json) |
| `android input tap 'id=com.google.android.apps.messaging:id/shutter_button' --device=emulator-5582` | [Native camera also produced the same Messages dialog](google-messages-native-camera.json) |

The standalone Android checks used the first built provider. The later [development APK build](assemble-development.log) adds fencing for expiry across publication and Android suspend. The shell operation and clipboard item are unchanged.
