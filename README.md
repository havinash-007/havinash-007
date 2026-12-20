# DualCam

A phone-first web app that records:

- **Vertical 9:16 and horizontal 16:9 at the same time** (plus optional square and uncropped) from one camera, each saved as its own video.
- **Front and back cameras together**, as picture-in-picture or split screen, plus each camera as its own file, where the browser allows two cameras at once.
- If the browser allows only one camera (iPhone), tap the switch button while recording to cut between front and back in the same video.

- **Camera and zoom per file:** each shape can use its own camera and zoom. Different cameras at once work where the browser allows two cameras (Android Chrome on some phones, desktop); on iPhone Safari a file with a different lens falls back to the main camera, while per-file zoom always works.

Also: pause/resume, 3 s or 10 s countdown, flash and zoom where the camera supports them, photos of every shape, drag to reframe, grid, mirror for selfies, sound on/off, 480p/720p/1080p, 24/30/60 fps, share or save each file.

It is one file, `index.html`, with no build step. The camera only works over https, so host it on GitHub Pages, Netlify or any https host.

## Browser support

| | Vertical + horizontal at once | Front + back at once |
|---|---|---|
| iPhone (Safari, Chrome, any iOS browser) | Yes, MP4 | No: iOS lets web pages use one camera at a time. Use switch-while-recording. |
| Android Chrome | Yes | Depends on the phone. The app tests it and falls back to switching. |
| Desktop Chrome / Edge | Yes | Yes with two webcams |

Recordings live in the page until you close it, so save or share them first.

## Native iPhone app
`ios/` holds a native SwiftUI version that records front and back cameras at the same time
(AVCaptureMultiCamSession). See `ios/README.md`. The GitHub Actions files are in `ios/ci-workflows/`
and are not active on this branch.
