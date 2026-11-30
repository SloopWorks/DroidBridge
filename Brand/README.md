# DroidAlly brand assets

The mark shows a phone and display connected by a mint line. The source vector is in [logo](logo/droidally-mark.svg). Keep the product mark and platform compatibility artwork visually separate.

| Surface | Files | Use |
|---|---|---|
| Mac launcher and fallback Player | [ICNS](../Resources/DroidAlly.icns), [iconset](../Resources/DroidAlly.iconset) | Bundled app and Finder icon with transparent edges at all standard sizes |
| Mac in-app | [Vector sources](macos), [bundled templates](../Resources/SidebarIcons) | Five primary workspace icons, tinted by AppKit |
| Android companion | [Adaptive launcher](../AndroidCompanion/app/src/main/res/mipmap-anydpi-v26/ic_droidally_launcher.xml), [shortcut mark](../AndroidCompanion/app/src/main/res/drawable/ic_bridge.xml), [status mark](../AndroidCompanion/app/src/main/res/drawable/ic_bridge_status.xml) | Launcher, themed icon, shortcuts, and monochrome status surfaces |
| Website hero | [Wide WebP](web/hero-wide.webp), [mobile WebP](web/hero-mobile.webp) | Use the dark left side of the wide image for HTML copy. On narrow layouts, place copy above the square image. |
| Website identity | [Light background wordmark](web/droidally-wordmark-light.svg), [dark background wordmark](web/droidally-wordmark-dark.svg), [favicon](web/favicon.svg) | Independent product identity |
| Android compatibility creative | [Credited example](web/compatibility-example.html) | Keep Google’s robot separate from the DroidAlly logo and retain the visible credit. Submit the final public creative for brand review. |

Run `python3 scripts/render-brand-assets.py` on macOS to regenerate the Mac icons and web wordmarks. [Image prompts and exports](IMAGE_PROMPTS.md) · [Rights and attribution](THIRD_PARTY.md)
