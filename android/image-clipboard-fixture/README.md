# DroidAlly image clipboard test fixture

This verification-only Android APK has an ordinary editable text field with an Android receive-content listener for images. The listener opens the image through its granted content URI and displays the decoded attachment. It reports the decoded dimensions, Android display ID, and SHA-256 of the opaque test image’s ARGB pixels. Text receipts record byte count and SHA-256. The fixture has no permissions or network client.

Run `scripts/verify-image-clipboard.sh --build-only <evidence-directory>` to build both verification apps without accessing a device or clipboard. Run `scripts/verify-image-clipboard.sh --run <evidence-directory>` with DroidBridge_API35 running on port 5580 and the DroidAlly Android clipboard provider installed. The run uses the real AppKit Edit menu and checks Command–V and Edit → Paste across the inline phone mirror and a native Android app window. The Mac harness holds the previous clipboard values only in memory and restores them if it still owns the synthetic clipboard item.

Use `--run-virtual` to test only the native Android app window when a separate draft is open on display 0.
