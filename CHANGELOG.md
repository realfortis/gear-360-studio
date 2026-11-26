# Changelog

## 0.4.1

- Distinguish a USB claim by macOS’s Image Capture service from other interface errors and from a timeout after the interface opens.
- Preserve the error reported by the preferred camera when macOS also lists other Samsung USB devices.
- Add macOS build checks and synthetic photo and USB tests for GitHub Actions.

## 0.4

- Attempt a targeted USB reconnect when macOS’s camera service holds the SM-R210 interface.
- Keep the camera session open from the file picker through import.

## 0.3

- Add 360° PNG and TIFF, flat 180° panoramas, and current-view JPEG export.
- Add library search, filters, Recently Deleted, and restore.
- Add experimental direct USB import and a universal macOS release build.

## 0.2

- Add the camera’s 1440 × 720 video mode and recheck existing clips at that resolution.

## 0.1

- Import, preview, stitch, and export photos and videos from the Gear 360.
