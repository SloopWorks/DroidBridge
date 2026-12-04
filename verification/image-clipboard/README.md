# Mac image clipboard verification

December 3, 2026. The native Android video view uses the standard macOS
**Command–V** and **Edit → Paste** responder paths. A supported Android editor
can use the clipboard image as an attachment in the current draft. Sending
belongs to the Android app's Send control.

## Design review

| Approach | Effect |
| --- | --- |
| Android clipboard with a granted image URI | Preserves the draft and uses the receiving editor's Paste behavior. The same path works in Phone Screen and native app windows. |
| Android share intent | Starts Android's sharing flow, which may prompt for a destination or open a different draft. |
| Custom Android keyboard | Requires the user to configure a keyboard and depends on that keyboard's connection to the editor. DroidAlly's hosted app windows use a hidden Android keyboard. |

The implementation uses the Android clipboard. AppKit reads the clipboard
when Paste runs, normalizes one image off the main actor, and keeps text on
the existing scrcpy control. A bounded PNG goes over the selected authorized ADB
transport. The Mac verifies the installed provider components before writing
bytes. The Companion checks the digest and image limits, then lets Android
grant access to the temporary content URI. The Mac samples the Android focus
on the owned display around staging and publication and cancels pending work
if its originating view loses focus.

## Installed Google Messages

- The dedicated Android 17 emulator's carrier disabled MMS. Google Messages
  gave the same attachment restriction for the typed clipboard and its own
  camera. [Android investigation](GOOGLE_MESSAGES_ANDROID.md)
- The dedicated Android 15 userdebug emulator temporarily enabled MMS for its
  simulated carrier using Android's carrier configuration test command. It
  ran the original signed Google Messages APK splits from the other owned
  emulator and received a simulated incoming test SMS. [Setup](messages-api35-setup.log)
- The copied DroidAlly app bundle used its bundled ADB runtime and Android
  Companion APK. The Mac driver clicked the real editor through Phone Screen
  and pressed Command–V with a synthetic image on the macOS clipboard.
  Messages displayed the matching image in the existing draft and presented
  **Send MMS**. The image stayed in the test draft.
  [Input run](installed-messages-paste.log) · [Android UI](installed-messages-draft.json) ·
  [Mac window](installed-messages-draft.png) · [Image copied](messages-mac-source.png)

## Regression checks

- The real AppKit launcher and Android fixture confirmed exact image pixels
  and unchanged Unicode text through Phone Screen and on native Android
  display 13 in a separate Mac app window.
  [Phone Screen results](live-fixture-full/results.json) ·
  [Native app window run](live-native-virtual-hid/run.log) ·
  [Native app window results](live-native-virtual-hid/results.json)
- Isolated Mac clipboard checks covered mixed image and text, scaling,
  transparency, Finder images and malformed data. [Mac checks](macos-input.log)
- `swift test` reported 407 tests, including four skips, with zero failures.
  [Swift tests](swift-test-final.log)
- `scripts/package.sh` built an ad-hoc Mac package with the current Android
  Companion. The copy outside the build tree passed deep signature verification
  and both distribution archives passed checksum checks.
  [Package](package-final.log) · [Installed checks](installed-package.log)

Physical Pixel verification remains with the owner.
