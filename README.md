# Gear 360 Studio

<img src="Resources/AppIcon.png" width="96" alt="Gear 360 Studio app icon">

An unofficial offline Mac utility for the 2017 Samsung Gear 360 (SM-R210). The universal release supports Intel and Apple silicon Macs running macOS 15 Sequoia or later.

> Direct USB import has been verified with a Gear 360 (2017) on an Intel Mac running Sequoia. Repeated scans listed the camera’s files and imported both a photo and a video with the microSD card still in the camera. Earlier connections on the same Mac sometimes timed out on the first MTP request.

## Import and organize

- **Import → USB Camera** scans the powered-on camera with its microSD card inserted. Select the files you want and click **Import Selected**. The USB connection reads and copies media. If macOS’s background camera service holds the Gear 360 interface, the app attempts to reconnect that camera and reserves the connection while you select files. Samsung documents the supplied USB-A–to–USB-C data cable and a USB-A adapter for USB-C Macs. [Samsung cable instructions](https://support-cacyber.samsung.com/cacyber/popup/iframe/pop_troubleshooting_fr.jsp?idx=884831&modelcode=SM-G781WZBAXAC)
- **Import → Files or Folder** accepts a card, a folder, or JPEG, PNG, TIFF and MP4 files. You can also drop files or folders into the window. The app keeps verified copies in **~/Library/Application Support/Gear 360 Studio**.
- Use the sidebar picker to switch between photos, videos, and Recently Deleted. The search field matches filenames. Select one item to preview or Command-click to select several.
- **Remove** moves the selection to **Recently Deleted**. Select **Restore** to return a copy to the library. **Move to Finder Trash** transfers the imported copy to Finder Trash and removes its library entry.

## USB troubleshooting

The Gear 360 appears as Samsung MTP in the Mac’s USB registry. The camera’s USB icon and the registry entry establish that the link was detected. A successful transfer also requires the camera to answer MTP requests over that link.

- **Image Capture service is holding the connection** means macOS reports its background camera service as the exclusive owner. The service can run with no window open. If Photos or Image Capture is open, quit it, reconnect the camera, and scan again.
- **USB interface is already claimed** means macOS rejected a second connection without identifying the Image Capture service as the owner. Quit any other camera import or MTP app, then reconnect.
- **Camera stopped responding** means the Mac detected the Gear 360 and the transfer timed out. Power the camera off and on with its microSD card inserted, then reconnect and rescan. A card reader is available as a fallback.

If you report a USB issue, include the app version, macOS version, Mac architecture, camera model, and exact dialog text. Leave out USB serial numbers and private file names.

## Wireless import status

Samsung’s Android pairing flow uses Wi-Fi Direct to transfer media. The camera’s Street View and iOS modes each broadcast a Wi-Fi network that a test Mac joined successfully. Repeated requests to the standard Open Spherical Camera HTTP port failed in Street View mode. Tests in iOS mode also yielded no usable HTTP response. Wireless file transfer is still under investigation. [Samsung SM-R210 manual](https://device.report/m/3cee22227e82089bf81efdb306de01ba29a634177d24be35596917d8af593412) · [Samsung Street View pairing instructions](https://www.samsung.com/hk_en/support/mobile-devices/how-do-i-connect-gear-360-to-google-street-view-app/)

## View and export

Single-lens photos and videos open in a flat viewer. In a 360° preview, drag or use the arrow keys to look around. Scroll or pinch to zoom. Dual-lens video previews use a cached, lower-resolution copy at up to 1280 pixels wide. Exports read the full-size library originals. The 1440 × 720 high-frame-rate recording mode is supported.

| Export option | Output |
| --- | --- |
| Original Files | Verified byte-for-byte copies, including single-lens media, with the source resolution, codec and metadata |
| 360° JPEG or MP4 | Full 2:1 panorama as a JPEG with GPano tags, or an H.264 MP4 with Spherical Video V2 tags and AAC audio when present |
| 360° PNG or TIFF | Full 2:1 photo panorama with lossless encoding and GPano tags |
| 180° Wide Panorama | A flat cylindrical JPEG, centered on the viewing direction when a single photo is open |
| Current View as JPEG | A flat JPEG using the open photo’s viewing direction, zoom, and aspect ratio, rendered from the full-size original |

Already-tagged panoramas are copied byte for byte when their existing format matches the export selection. Stitching produces new pixels. Choose PNG or TIFF for lossless encoding of stitched photos. Stitched JPEG and H.264 MP4 exports use lossy encoding at full panorama width, including 4096 × 2048 for 4K video. 360 playback depends on the viewer’s format and metadata support. The export queue shows progress and lets you retry unfinished jobs. The app adds a numeric suffix when a filename already exists.

For an unrecognized camera file at a supported size, choose **Use SM-R210 Profile** if its original frame contains two side-by-side fisheye images. The profiles use published starting calibrations. Fixed blending can show ghosting near the seam for nearby objects. [Community SM-R210 calibration profiles](https://github.com/ultramango/gear360pano), [GPano XMP](https://developers.google.com/streetview/spherical-metadata), [Spherical Video V2](https://github.com/google/spatial-media/blob/master/docs/spherical-video-v2-rfc.md)

## Build and package

Use Xcode with a macOS 15 SDK. **./build.sh** builds a local app for the host architecture. **./release.sh** produces a universal ZIP from source. An optional first argument sets the output directory. The default ZIP uses an ad hoc signature for local development.

For distribution to other Macs, use a Developer ID Application identity installed in the signing Mac’s Keychain. Create a notarytool Keychain profile for the Apple Developer team, then run:

    GEAR360_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
    GEAR360_NOTARY_PROFILE='gear360-notary' \
    ./release.sh

With both variables set, the script signs the universal app with the hardened runtime, submits the ZIP to Apple, verifies and staples the accepted ticket to the app, then recreates the ZIP for distribution. The release archive contains only the app and its bundled notices. [Apple’s distribution and notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

For an alternate Xcode installation, set **GEAR360_SWIFTC** and **GEAR360_SDK** to the compiler and SDK paths. **./test.sh** generates synthetic photo and video fixtures and tests the USB protocol against a simulated camera. **./test.sh --photos-only** runs the photo and simulated USB checks without requiring video encoding. GitHub Actions also builds and verifies the universal app.


## Third-party notices

See [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt) for the license covering the upstream calibration data used by the app.
