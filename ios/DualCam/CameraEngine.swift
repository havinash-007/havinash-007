import AVFoundation
import ImageIO
import CoreImage
import Photos
import SwiftUI
import UIKit

struct CaptureSettings: Equatable, Codable {
    var dual = true                                   // front + back together
    var facing: AVCaptureDevice.Position.RawValue = AVCaptureDevice.Position.back.rawValue
    var shapes: Set<OutputShape> = [.vertical, .horizontal]
    var separateFiles = true                          // also save each camera on its own
    var layout: DualLayout = .pip
    var corner: InsetCorner = .topRight
    var insetScale: CGFloat = 0.34
    var long = 1920                                   // 1920 = 1080p, 1280 = 720p
    var fps = 30
    var mirrorFront = true
    var swap = false                                  // front camera as the big picture
    var countdown = 0
    var audio = true
    var saveToPhotos = true

    var position: AVCaptureDevice.Position { AVCaptureDevice.Position(rawValue: facing) ?? .back }
    /// Settings that need the camera session rebuilt.
    var sessionKey: String { "\(dual)-\(facing)-\(long)-\(fps)-\(mirrorFront)-\(audio)" }
}

enum RecordState { case idle, countdown, recording, paused, finishing }

struct Clip: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let name: String
    let isPhoto: Bool
}

final class CameraEngine: NSObject, ObservableObject {

    // MARK: Published UI state (main thread)
    @Published var preview: CGImage?
    @Published var thumb: CGImage?
    @Published var primaryShape: OutputShape = .vertical
    @Published var state: RecordState = .idle
    @Published var elapsed: TimeInterval = 0
    @Published var countdownLeft = 0
    @Published var message: String?
    @Published var clips: [Clip] = []
    @Published var dualRunning = false
    @Published var torchAvailable = false
    @Published var torchOn = false
    @Published var maxZoom: CGFloat = 1
    @Published var zoom: CGFloat = 1
    @Published var cameraNote = ""
    @Published var settings: CaptureSettings {
        didSet {
            save()
            if !skipReconfigure, oldValue.sessionKey != settings.sessionKey, state == .idle { configureSession() }
            let s = settings
            dataQueue.async { self.live = s }
            if !settings.shapes.contains(primaryShape), let first = orderedShapes.first { setPrimary(first) }
        }
    }

    let multiCamSupported = AVCaptureMultiCamSession.isMultiCamSupported

    var orderedShapes: [OutputShape] { OutputShape.allCases.filter { settings.shapes.contains($0) } }

    private var skipReconfigure = false

    // MARK: Capture
    private var session: AVCaptureSession?
    private let sessionQueue = DispatchQueue(label: "dualcam.session")
    private let dataQueue = DispatchQueue(label: "dualcam.data", qos: .userInitiated)
    private var backDevice: AVCaptureDevice?
    private var frontDevice: AVCaptureDevice?
    private let backOutput = AVCaptureVideoDataOutput()
    private let frontOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    // MARK: Data-queue state
    private var live: CaptureSettings
    private var isDual = false
    private var mainFrame: CIImage?      // latest frame of the "back" (or only) output
    private var otherFrame: CIImage?     // latest front frame in dual mode
    private var frameCount = 0
    private var writers: [OutputShape: Recorder] = [:]
    private var rawWriters: [String: Recorder] = [:]
    private var recording = false
    private var paused = false
    private var needsResync = false
    private var lastVideoTime = CMTime.invalid
    private var pauseOffset = CMTime.zero
    private var recordStart = CMTime.invalid
    private var snapRequested = false
    private var focus = CGPoint(x: 0.5, y: 0.5)
    private var previewShape: OutputShape = .vertical
    private var clipStamp = ""

    override init() {
        let saved = (UserDefaults.standard.data(forKey: "settings"))
            .flatMap { try? JSONDecoder().decode(CaptureSettings.self, from: $0) } ?? CaptureSettings()
        var start = saved
        if !AVCaptureMultiCamSession.isMultiCamSupported { start.dual = false }
        settings = start
        live = start
        super.init()
        primaryShape = orderedShapes.first ?? .vertical
        previewShape = primaryShape
    }

    private func save() {
        if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: "settings") }
    }

    private func say(_ text: String) {
        DispatchQueue.main.async { self.message = text }
    }

    // MARK: Start

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { videoOK in
            guard videoOK else {
                self.say("Camera access is off. Turn it on in Settings > DualCam.")
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.configureSession()
            }
        }
    }

    func setPrimary(_ shape: OutputShape) {
        primaryShape = shape
        dataQueue.async { self.previewShape = shape; self.focus = CGPoint(x: 0.5, y: 0.5) }
    }

    func setFocus(_ p: CGPoint) {
        dataQueue.async { self.focus = p }
    }

    // MARK: Session setup

    func configureSession() {
        let s = settings
        sessionQueue.async { [self] in
            if let old = session {
                old.stopRunning()
                old.beginConfiguration()
                old.inputs.forEach { old.removeInput($0) }
                old.outputs.forEach { old.removeOutput($0) }
                old.commitConfiguration()
            }
            session = nil
            let wantDual = s.dual && AVCaptureMultiCamSession.isMultiCamSupported
            let ok = wantDual ? buildMulti(s) : buildSingle(s)
            if !ok, wantDual {
                say("Front + back couldn't start on this iPhone, so it's recording one camera.")
                _ = buildSingle(s)
            }
            session?.startRunning()
            updateDeviceUI()
        }
    }

    private func device(_ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    private func setupVideoOutput(_ out: AVCaptureVideoDataOutput) {
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: dataQueue)
    }

    private func orient(_ c: AVCaptureConnection, front: Bool, mirror: Bool) {
        if #available(iOS 17.0, *) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        } else if c.isVideoOrientationSupported {
            c.videoOrientation = .portrait
        }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = front && mirror
        }
        if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .auto }
    }

    private func setFrameRate(_ d: AVCaptureDevice, _ fps: Int) {
        let ranges = d.activeFormat.videoSupportedFrameRateRanges
        guard let r = ranges.first(where: { $0.maxFrameRate >= Double(fps) }) ?? ranges.first else { return }
        let use = min(Double(fps), r.maxFrameRate)
        let dur = CMTime(value: 1, timescale: CMTimeScale(use))
        d.activeVideoMinFrameDuration = dur
        d.activeVideoMaxFrameDuration = dur
    }

    /// Picks the largest multi-cam format no wider than `maxWidth`, preferring 4:3
    /// (more picture to crop both vertical and horizontal from).
    private func multiCamFormat(_ d: AVCaptureDevice, maxWidth: Int32, fps: Int) -> AVCaptureDevice.Format? {
        let candidates = d.formats.filter { f in
            let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return f.isMultiCamSupported && dim.width <= maxWidth &&
                f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(min(fps, 30)) }
        }
        return candidates.max { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            let fourThreeA = abs(Double(da.width) / Double(da.height) - 4.0 / 3.0) < 0.01
            let fourThreeB = abs(Double(db.width) / Double(db.height) - 4.0 / 3.0) < 0.01
            if da.width != db.width { return da.width < db.width }
            return !fourThreeA && fourThreeB
        }
    }

    private func buildMulti(_ s: CaptureSettings) -> Bool {
        guard let back = device(.back), let front = device(.front) else { return false }
        let ms = AVCaptureMultiCamSession()
        ms.beginConfiguration()
        defer { ms.commitConfiguration() }

        guard let backIn = try? AVCaptureDeviceInput(device: back),
              let frontIn = try? AVCaptureDeviceInput(device: front),
              ms.canAddInput(backIn), ms.canAddInput(frontIn) else { return false }
        ms.addInputWithNoConnections(backIn)
        ms.addInputWithNoConnections(frontIn)

        for out in [backOutput, frontOutput] {
            setupVideoOutput(out)
            guard ms.canAddOutput(out) else { return false }
            ms.addOutputWithNoConnections(out)
        }

        func connect(_ input: AVCaptureDeviceInput, _ d: AVCaptureDevice, _ out: AVCaptureVideoDataOutput, front: Bool) -> Bool {
            guard let port = input.ports(for: .video, sourceDeviceType: d.deviceType, sourceDevicePosition: d.position).first else { return false }
            let c = AVCaptureConnection(inputPorts: [port], output: out)
            guard ms.canAddConnection(c) else { return false }
            ms.addConnection(c)
            orient(c, front: front, mirror: s.mirrorFront)
            return true
        }
        guard connect(backIn, back, backOutput, front: false),
              connect(frontIn, front, frontOutput, front: true) else { return false }

        if s.audio, let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic), ms.canAddInput(micIn) {
            ms.addInputWithNoConnections(micIn)
            audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
            if ms.canAddOutput(audioOutput) {
                ms.addOutputWithNoConnections(audioOutput)
                if let port = micIn.ports.first(where: { $0.mediaType == .audio }) {
                    let c = AVCaptureConnection(inputPorts: [port], output: audioOutput)
                    if ms.canAddConnection(c) { ms.addConnection(c) }
                }
            }
        }

        // Two cameras share a hardware budget: step down until it fits.
        var fits = false
        for width: Int32 in [Int32(s.long), 1280, 640] where width <= Int32(s.long) || width == 640 {
            guard let bf = multiCamFormat(back, maxWidth: width, fps: s.fps),
                  let ff = multiCamFormat(front, maxWidth: width, fps: s.fps) else { continue }
            do {
                try back.lockForConfiguration(); back.activeFormat = bf; setFrameRate(back, s.fps); back.unlockForConfiguration()
                try front.lockForConfiguration(); front.activeFormat = ff; setFrameRate(front, s.fps); front.unlockForConfiguration()
            } catch { continue }
            if ms.hardwareCost <= 1.0 {
                fits = true
                let dim = CMVideoFormatDescriptionGetDimensions(bf.formatDescription)
                DispatchQueue.main.async { self.cameraNote = "Both cameras running at \(dim.width)×\(dim.height)." }
                break
            }
        }
        guard fits else { return false }

        backDevice = back
        frontDevice = front
        session = ms
        dataQueue.async { self.isDual = true; self.mainFrame = nil; self.otherFrame = nil }
        DispatchQueue.main.async { self.dualRunning = true }
        return true
    }

    private func buildSingle(_ s: CaptureSettings) -> Bool {
        let pos = s.position
        guard let cam = device(pos) ?? device(.back) else {
            say("No camera found.")
            return false
        }
        let ss = AVCaptureSession()
        ss.beginConfiguration()
        defer { ss.commitConfiguration() }
        let preset: AVCaptureSession.Preset = s.long >= 1920 ? .hd1920x1080 : .hd1280x720
        ss.sessionPreset = ss.canSetSessionPreset(preset) ? preset : .high

        guard let input = try? AVCaptureDeviceInput(device: cam), ss.canAddInput(input) else { return false }
        ss.addInput(input)
        setupVideoOutput(backOutput)
        guard ss.canAddOutput(backOutput) else { return false }
        ss.addOutput(backOutput)
        if let c = backOutput.connection(with: .video) { orient(c, front: cam.position == .front, mirror: s.mirrorFront) }
        if (try? cam.lockForConfiguration()) != nil { setFrameRate(cam, s.fps); cam.unlockForConfiguration() }

        if s.audio, let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic), ss.canAddInput(micIn) {
            ss.addInput(micIn)
            audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
            if ss.canAddOutput(audioOutput) { ss.addOutput(audioOutput) }
        }

        backDevice = cam.position == .back ? cam : nil
        frontDevice = cam.position == .front ? cam : nil
        session = ss
        dataQueue.async { self.isDual = false; self.mainFrame = nil; self.otherFrame = nil }
        DispatchQueue.main.async {
            self.dualRunning = false
            self.cameraNote = s.dual && !self.multiCamSupported
                ? "This iPhone can't run two cameras at once (needs iPhone XS, XR or newer)."
                : "One camera running."
        }
        return true
    }

    private func updateDeviceUI() {
        let d = backDevice ?? frontDevice
        let torch = d?.hasTorch ?? false
        let maxZ = min(d?.activeFormat.videoMaxZoomFactor ?? 1, 10)
        DispatchQueue.main.async {
            self.torchAvailable = torch
            self.torchOn = false
            self.maxZoom = maxZ
            self.zoom = 1
        }
    }

    // MARK: Controls

    func flip() {
        if dualRunning {
            settings.swap.toggle()
            return
        }
        guard state == .idle || state == .recording || state == .paused else { return }
        let next: AVCaptureDevice.Position = settings.position == .back ? .front : .back
        if state == .idle {
            settings.facing = next.rawValue
        } else {
            // Switch camera mid-recording: swap the input on the running session.
            sessionQueue.async { [self] in
                guard let ss = session, !(ss is AVCaptureMultiCamSession),
                      let cam = device(next), let newIn = try? AVCaptureDeviceInput(device: cam) else { return }
                ss.beginConfiguration()
                for i in ss.inputs { if let di = i as? AVCaptureDeviceInput, di.device.hasMediaType(.video) { ss.removeInput(di) } }
                if ss.canAddInput(newIn) { ss.addInput(newIn) }
                if let c = backOutput.connection(with: .video) { orient(c, front: next == .front, mirror: settings.mirrorFront) }
                ss.commitConfiguration()
                backDevice = next == .back ? cam : nil
                frontDevice = next == .front ? cam : nil
                updateDeviceUI()
                DispatchQueue.main.async {
                    // Remember the camera without rebuilding the session.
                    self.skipReconfigure = true
                    self.settings.facing = next.rawValue
                    self.skipReconfigure = false
                }
            }
        }
    }

    func toggleTorch() {
        guard let d = backDevice ?? frontDevice, d.hasTorch else { return }
        let on = !torchOn
        sessionQueue.async {
            do {
                try d.lockForConfiguration()
                d.torchMode = on ? .on : .off
                d.unlockForConfiguration()
                DispatchQueue.main.async { self.torchOn = on }
            } catch {}
        }
    }

    func setZoom(_ z: CGFloat) {
        zoom = z
        guard let d = backDevice ?? frontDevice else { return }
        sessionQueue.async {
            if (try? d.lockForConfiguration()) != nil {
                d.videoZoomFactor = max(1, min(z, d.activeFormat.videoMaxZoomFactor))
                d.unlockForConfiguration()
            }
        }
    }

    func snapPhoto() { dataQueue.async { self.snapRequested = true } }

    // MARK: Recording

    private var timer: Timer?
    private var startDate = Date()
    private var pausedTotal: TimeInterval = 0
    private var pausedAt: Date?

    func toggleRecord() {
        switch state {
        case .idle: beginCountdown()
        case .countdown: state = .idle
        case .recording, .paused: stopRecording()
        case .finishing: break
        }
    }

    private func beginCountdown() {
        let n = settings.countdown
        guard n > 0 else { startRecording(); return }
        state = .countdown
        countdownLeft = n
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
            guard self.state == .countdown else { t.invalidate(); return }
            self.countdownLeft -= 1
            if self.countdownLeft <= 0 { t.invalidate(); self.startRecording() }
        }
    }

    private func startRecording() {
        let s = settings
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = "DualCam-" + fmt.string(from: Date())
        let dir = FileManager.default.temporaryDirectory
        do {
            var w: [OutputShape: Recorder] = [:]
            for shape in s.shapes {
                w[shape] = try Recorder(url: dir.appendingPathComponent("\(stamp)-\(shape.rawValue).mp4"),
                                        size: shape.size(long: s.long), fps: s.fps, audio: s.audio)
            }
            dataQueue.async {
                self.writers = w
                self.rawWriters = [:]
                self.clipStamp = stamp
                self.pauseOffset = .zero
                self.lastVideoTime = .invalid
                self.needsResync = false
                self.paused = false
                self.recording = true
            }
        } catch {
            message = "Recording couldn't start."
            return
        }
        state = .recording
        startDate = Date(); pausedTotal = 0; pausedAt = nil; elapsed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            guard self.state == .recording else { return }
            self.elapsed = Date().timeIntervalSince(self.startDate) - self.pausedTotal
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func togglePause() {
        if state == .recording {
            state = .paused
            pausedAt = Date()
            dataQueue.async { self.paused = true }
        } else if state == .paused {
            state = .recording
            if let p = pausedAt { pausedTotal += Date().timeIntervalSince(p) }
            pausedAt = nil
            dataQueue.async { self.paused = false; self.needsResync = true }
        }
    }

    private func stopRecording() {
        state = .finishing
        timer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
        let toPhotos = settings.saveToPhotos
        dataQueue.async {
            self.recording = false
            let all = Array(self.writers.values) + Array(self.rawWriters.values)
            self.writers = [:]
            self.rawWriters = [:]
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for r in all {
                group.enter()
                r.finish { url in
                    if let url { lock.lock(); urls.append(url); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                let sorted = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
                self.clips.insert(contentsOf: sorted.map { Clip(url: $0, name: $0.lastPathComponent, isPhoto: false) }, at: 0)
                self.state = .idle
                self.message = sorted.isEmpty ? "Nothing was recorded." :
                    "Saved \(sorted.count) video\(sorted.count == 1 ? "" : "s")\(toPhotos ? " to Photos" : "")."
                if toPhotos { self.saveToPhotos(sorted, photo: false) }
            }
        }
    }

    private func saveToPhotos(_ urls: [URL], photo: Bool) {
        guard !urls.isEmpty else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                self.say("Photos access is off, so files are only in the in-app list. Turn on Photos access in Settings > DualCam.")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                for u in urls {
                    PHAssetCreationRequest.forAsset().addResource(with: photo ? .photo : .video, fileURL: u, options: nil)
                }
            }) { ok, _ in
                if !ok { self.say("Couldn't save to Photos. The files are still in the in-app list.") }
            }
        }
    }

    // MARK: Frame handling (data queue)

    private func handleVideo(_ sample: CMSampleBuffer, isFront: Bool) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        let time = CMSampleBufferGetPresentationTimeStamp(sample)

        if isDual && isFront {
            otherFrame = image
            writeRaw(sample, key: "front-camera")
            return
        }
        mainFrame = image
        if isDual { writeRaw(sample, key: "back-camera") }

        // Pause handling: frames are dropped while paused, and the gap is removed on resume.
        var outTime = time
        if recording {
            if paused { return renderPreview() }
            if needsResync, lastVideoTime.isValid {
                pauseOffset = pauseOffset + (time - lastVideoTime) - CMTime(value: 1, timescale: CMTimeScale(live.fps))
                needsResync = false
            }
            lastVideoTime = time
            outTime = time - pauseOffset
        }

        let s = live
        let (big, small): (CIImage?, CIImage?) = isDual
            ? (s.swap ? (otherFrame, mainFrame) : (mainFrame, otherFrame))
            : (mainFrame, nil)

        if recording {
            for (shape, w) in writers {
                let frame = Compositor.compose(main: big, sub: small, size: w.size, layout: s.layout,
                                               corner: s.corner, insetScale: s.insetScale,
                                               focus: shape == previewShape ? focus : CGPoint(x: 0.5, y: 0.5))
                w.append(image: frame, at: outTime, context: ciContext)
            }
        }
        if snapRequested {
            snapRequested = false
            takePhotos(big: big, small: small, settings: s)
        }
        renderPreview(big: big, small: small, settings: s)
    }

    private func renderPreview() {
        let s = live
        let (big, small): (CIImage?, CIImage?) = isDual
            ? (s.swap ? (otherFrame, mainFrame) : (mainFrame, otherFrame))
            : (mainFrame, nil)
        renderPreview(big: big, small: small, settings: s)
    }

    private func renderPreview(big: CIImage?, small: CIImage?, settings s: CaptureSettings) {
        frameCount += 1
        let shapes = OutputShape.allCases.filter { s.shapes.contains($0) }
        let primary = shapes.contains(previewShape) ? previewShape : (shapes.first ?? .vertical)
        let pSize = primary.size(long: 960)
        let pFrame = Compositor.compose(main: big, sub: small, size: pSize, layout: s.layout,
                                        corner: s.corner, insetScale: s.insetScale, focus: focus)
        let main = ciContext.createCGImage(pFrame, from: CGRect(origin: .zero, size: pSize))

        var thumbImage: CGImage?
        let other = shapes.first { $0 != primary }
        if let other, frameCount % 3 == 0 {
            let tSize = other.size(long: 320)
            let tFrame = Compositor.compose(main: big, sub: small, size: tSize, layout: s.layout,
                                            corner: s.corner, insetScale: s.insetScale, focus: CGPoint(x: 0.5, y: 0.5))
            thumbImage = ciContext.createCGImage(tFrame, from: CGRect(origin: .zero, size: tSize))
        }
        let hasOther = other != nil
        DispatchQueue.main.async {
            self.preview = main
            if let thumbImage { self.thumb = thumbImage } else if !hasOther { self.thumb = nil }
        }
    }

    private func writeRaw(_ sample: CMSampleBuffer, key: String) {
        guard recording, !paused, live.separateFiles, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        if rawWriters[key] == nil {
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(clipStamp)-\(key).mp4")
            rawWriters[key] = try? Recorder(url: url, size: size, fps: live.fps, audio: live.audio)
        }
        guard let shifted = sample.shifted(by: pauseOffset) else { return }
        rawWriters[key]?.append(video: shifted)
    }

    private func handleAudio(_ sample: CMSampleBuffer) {
        guard recording, !paused, !needsResync, let shifted = sample.shifted(by: pauseOffset) else { return }
        for w in writers.values { w.append(audio: shifted) }
        for w in rawWriters.values { w.append(audio: shifted) }
    }

    private func takePhotos(big: CIImage?, small: CIImage?, settings s: CaptureSettings) {
        var urls: [URL] = []
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = "DualCam-photo-" + fmt.string(from: Date())
        for shape in OutputShape.allCases where s.shapes.contains(shape) {
            let size = shape.size(long: s.long)
            let frame = Compositor.compose(main: big, sub: small, size: size, layout: s.layout,
                                           corner: s.corner, insetScale: s.insetScale,
                                           focus: shape == previewShape ? focus : CGPoint(x: 0.5, y: 0.5))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(stamp)-\(shape.rawValue).jpg")
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let data = ciContext.jpegRepresentation(of: frame, colorSpace: cs,
                                                       options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]),
               (try? data.write(to: url)) != nil {
                urls.append(url)
            }
        }
        let save = s.saveToPhotos
        DispatchQueue.main.async {
            self.clips.insert(contentsOf: urls.map { Clip(url: $0, name: $0.lastPathComponent, isPhoto: true) }, at: 0)
            self.message = "Saved \(urls.count) photo\(urls.count == 1 ? "" : "s")."
            if save { self.saveToPhotos(urls, photo: true) }
        }
    }
}

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            handleAudio(sampleBuffer)
        } else {
            handleVideo(sampleBuffer, isFront: output === frontOutput)
        }
    }
}
