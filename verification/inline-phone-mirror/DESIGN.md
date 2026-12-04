# DroidAlly Phone Screen

A connected Android screen should be the first thing a person can use when opening the DroidAlly management window. Apps remains one click away for launching individual Android apps in their own Mac windows.

## Layout options

### Dedicated Phone Screen workspace

```text
┌──────────────────────────────────────────────────────────────────┐
│ DroidAlly                              [ Android device ▾ ] [⟳] │
├──────────────────┬───────────────────────────────────────────────┤
│ Phone Screen     │ Selected-device connection status             │
│ Apps             │                                               │
│ Sessions         │ Phone Screen       [Browse Apps] [Mirror ⏽]   │
│ Handoff          │ Pixel 10 Pro · Mirroring                      │
│ Notifications    │                ┌──────────┐                   │
│ Devices          │                │ Android  │                   │
│                  │                │ screen   │                   │
│                  │                │          │                   │
│                  │                └──────────┘                   │
│ Settings…        │          [Back] [Home] [Overview] [Browse Apps] │
└──────────────────┴───────────────────────────────────────────────┘
```

The stage gets the full detail area and fits portrait and landscape video. The existing sidebar and a Browse Apps action make the next step visible. The mirror appears on its own workspace, so navigating to Apps frees up the full catalog width.

### Screen and app catalog side by side

```text
┌──────────────────┬───────────────────────┬───────────────────────┐
│ Existing sidebar │ Phone Screen  [⏽]    │ Apps                  │
│                  │                       │ [Search apps       ]  │
│                  │      Live screen      │ App list              │
│ Settings…        │                       │ [Launch] [Mac App…]   │
└──────────────────┴───────────────────────┴───────────────────────┘
```

This gives direct access to both workflows. At the 920-point minimum window width, the combined layout would compress the app identity and launch controls. A stacked variant uses the shared minimum height for both a portrait screen and a scrollable catalog.

### Persistent screen inspector

```text
┌──────────────────┬────────────────────────────┬──────────────────┐
│ Existing sidebar │ Active workspace           │ Phone Screen [⏽] │
│                  │ Apps, Sessions, Handoff,    │   Live screen    │
│ Settings…        │ Notifications or Devices   │                  │
└──────────────────┴────────────────────────────┴──────────────────┘
```

A collapsible inspector keeps the phone available during other tasks. Its visible width and focus behavior would need to work across every workspace, including pairing and session recovery. It would also keep the live phone visible during unrelated work.

## Selected design

Use the dedicated Phone Screen workspace as the ordinary management window’s initial destination. Keep the native titlebar, toolbar device selector, connection information, and sidebar material. Place Phone Screen first in the sidebar and give it Command–6. Preserve Command–1 through Command–5 for Apps, Sessions, Handoff, Notifications, and Devices.

Use the system font, semantic AppKit text and background colors, and the existing detail margins. Align the title, device name, and mirror state to the leading edge. Use a visible native control to start and stop mirroring. Center the decoded image in an aspect-fit stage with its original proportions and a restrained edge treatment. Let the surrounding panel follow the window appearance and limit any dark matte to the video surface. Use the live Android pixels as the primary visual and omit decorative handset hardware. The image and controls should fit at both 920 × 640 and 1160 × 780 points.

## Interaction and states

- Start automatically when the selected ADB device is authorized and ready and Phone Screen is visible. The catalog and companion pairing can load independently.
- Announce mirroring once the first decoded frame arrives. Until then, distinguish a disconnected phone, Android starting, required USB debugging authorization, and a stream connecting. Offer the existing connection workspace when setup is needed.
- A sleeping device can ask the user to wake it. Give a failed stream an explicit Retry action. Clear the previous image when the device changes, disconnects, or the user stops the stream.
- Keep the stopped state visible and save the user’s choice on this Mac. Starting and stopping this mirror controls whether DroidAlly displays the screen. The separate Device Settings controls manage the Android panel’s power.
- Fit the Android display after rotation and translate pointer input within the same fitted rectangle. Clicking the live view may focus Android input. Connection and frame updates leave macOS focus and the chosen sidebar destination in place. The device selector, Browse Apps, and normal macOS navigation remain reachable by keyboard.
- Suspend the automatic stream when the workspace is no longer shown. Resume it when the user returns to Phone Screen with mirroring enabled. Reconnect without bringing the window forward or redirecting another workspace.
- Give an explicit current-screen window precedence for the same device. Show that the screen is in use and resume inline mirroring when the separate window closes and releases its capture.
- Keep Apps, Sessions, Handoff, Notifications, and Devices as separate full-width destinations. Browsing apps and launching one in its own window remain available regardless of the current mirror state.
