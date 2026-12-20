# DualCam for iPhone

A native iPhone app that records **front and back cameras at the same time**
(using Apple's `AVCaptureMultiCamSession`), and saves **vertical 9:16, horizontal 16:9
and square** versions of every take at once.

## Features
- Front + back together: picture-in-picture (pick the corner and size) or split screen, swap which camera is big
- Vertical, horizontal and square files from one take, plus each camera as its own file
- Each file picks its own lens (main, ultra wide, telephoto, selfie) and zoom, e.g. ultra wide for 16:9 and main for 9:16, recorded at the same time on iPhones that can run those lenses together
- One-camera mode, with switching between front and back mid-recording
- Pause/resume, 3 s or 10 s countdown, flash, zoom, photo of every shape
- Drag the preview to reframe, double-tap to re-centre
- 720p or 1080p, 24/30/60 fps, mirror the selfie camera, sound on or off
- Saves to Photos automatically; share any file from the Recordings list

Needs **iPhone XS, XR or newer** for front + back at once (older iPhones get one-camera mode).
Targets iOS 16 or later.

## Files
- `DualCam/CameraEngine.swift`: camera sessions, frame handling, recording, Photos
- `DualCam/Compositor.swift`: builds each output frame (crop, PiP, split) with Core Image
- `DualCam/Recorder.swift`: one `AVAssetWriter` per output file
- `DualCam/ContentView.swift`: the camera screen, settings and recordings list
- `project.yml`: XcodeGen project description (no `.xcodeproj` is checked in)
- `.github/workflows/build-ipa.yml`: builds an unsigned `.ipa` on GitHub's Mac runners

## Install on your iPhone

### With a Mac (free)
1. Install Xcode from the Mac App Store, and Homebrew if you don't have it.
2. In Terminal, in this folder: `brew install xcodegen && xcodegen generate`
3. Open `DualCam.xcodeproj`. Under the DualCam target, Signing & Capabilities, pick your Apple ID as Team
   (Xcode > Settings > Accounts to add it) and change the bundle identifier to something unique.
4. Connect the iPhone, turn on Settings > Privacy & Security > Developer Mode, and press Run.
5. The first time, trust the developer in Settings > General > VPN & Device Management.

With a free Apple ID the app stops opening after 7 days; press Run again to renew it.
A paid Apple Developer Program membership makes installs last a year and allows TestFlight.

No XcodeGen? Create a new iOS App project in Xcode named DualCam (SwiftUI), replace its Swift files with
the four in `DualCam/`, and add the camera, microphone and "Photo Library Additions" usage descriptions
under the target's Info tab.

### iPhone only, no computer
Everything below is done in Safari or apps on the iPhone.

1. **Check it builds (free).** Put this folder in a GitHub repo. The "Check build" workflow compiles it on
   GitHub's Mac runners on every push, so compile errors show up in the Actions tab.
2. **Join the Apple Developer Program** ($99 a year) in the Apple Developer app (Account > Enroll Now).
   Individuals can enrol on iPhone with a government photo ID. There is no free way to install your own
   app on an iPhone without a computer.
3. **Create the app record** in App Store Connect (the website or the App Store Connect app):
   New App, platform iOS, bundle ID `com.havinash.dualcam` (or set your own as the repo variable `BUNDLE_ID`).
4. **Make an API key** in App Store Connect > Users and Access > Integrations > App Store Connect API,
   role Admin. Note the Key ID and Issuer ID and download the `.p8` file (only offered once).
5. **Add repo secrets** in GitHub > Settings > Secrets and variables > Actions:
   `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (the whole text of the .p8 file) and `APPLE_TEAM_ID`
   (Membership details in the Apple Developer app).
6. **Run "Send to TestFlight"** from the Actions tab. When the build finishes processing, add yourself
   as an internal tester in App Store Connect > TestFlight and install it with the TestFlight app.
   Internal TestFlight builds last 90 days; run the workflow again for a fresh one.

Codemagic (250 free Mac build minutes a month for personal accounts) can do steps 4 to 6 instead, with
its own screens for the Apple key, but it still needs the repo and the paid membership.

## Not yet tested
This code was written without access to a Mac or iPhone, so it has not been compiled.
Expect to fix a small error or two the first time Xcode builds it.
