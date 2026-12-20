import AVFoundation
import CoreImage
import ImageIO
import Photos
import SwiftUI
import UIKit

/// The physical cameras a file can record from.
enum Lens: String, CaseIterable, Identifiable, Codable {
    case wide, ultraWide, telephoto, front

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wide: return "Main 1×"
        case .ultraWide: return "Ultra wide 0.5×"
        case .telephoto: return "Telephoto"
        case .front: return "Selfie"
        }
    }

    var device: AVCaptureDevice? {
        switch self {
        case .wide: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .telephoto: return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    var fileName: String { self == .front ? "selfie-camera" : "\(rawValue)-camera" }
}

/// Settings for one output file.
struct OutputConfig: Codable, Equatable {
    var lens: Lens = .wide
    var zoom: CGFloat = 1
}

struct CaptureSettings: Equatable, Codable {
    var dual = true                                   // front + back together
    var selfie = false                                // one-camera mode: every file uses the selfie camera
    var shapes: Set<OutputShape> = [.vertical, .horizontal]
    var outputs: [String: OutputConfig] = [:]         // per file, keyed by OutputShape.rawValue
    var separateFiles = true                          // also save each camera on its own
    var layout: DualLayout = .pip
    var corner: InsetCorner = .topRight
    var insetScale: CGFloat = 0.34
    var long = 1920                                   // 1920 = 1080p, 1280 = 720p
    var fps = 30
    var mirrorFront = true
    var swap = false                                  // selfie camera as the big picture
    var countdown = 0
    var audio = true
    var saveToPhotos = true

    func config(_ shape: OutputShape) -> OutputConfig { outputs[shape.rawValue] ?? OutputConfig() }
    mutating func setConfig(_ shape: OutputShape, _ c: OutputConfig) { outputs[shape.rawValue] = c }

    /// Settings that need the camera session rebuilt.
    var sessionKey: String {
        let lenses = OutputShape.allCases.filter { shapes.contains($0) }.map { config($0).lens.rawValue }.joined(separator: ",")
        return "\(dual)-\(selfie)-\(lenses)-\(long)-\(fps)-\(mirrorFront)-\(audio)"
    }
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
    let availableLenses: [Lens] = Lens.allCases.filter { $0.device != nil }

    var orderedShapes: [OutputShape] { OutputShape.allCases.filter { settings.shapes.contains($0) } }

    private var skipReconfigure = false

    // MARK: Capture (session queue)
    private var session: AVCaptureSession?
    private let sessionQueue = DispatchQueue(label: "dualcam.session")
    private let dataQueue = DispatchQueue(label: "dualcam.data", qos: .userInitiated)
    private var devices: [String: AVCaptureDevice] = [:]
    private var videoOutputs: [AVCaptureVideoDataOutput] = []
    private let audioOutput = AVCaptureAudioDataOutput()
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    // MARK: Data-queue state
    private var live: CaptureSettings
    private var running: [Lens] = []
    private var solo = true
    private var outputKeys: [ObjectIdentifier: String] = [:]
    private var frames: [String: CIImage] = [:]
    private var frameCount = 0
    private var writers: [OutputShape: Recorder] = [:]
    private var rawWriters: [String: Recorder] = [:]
    private var recording = false
    private var paused = false
    private var pauseStarted = CMTime.invalid
    private var pauseOffset = CMTime.zero
    private var syncClock: CMClock = CMClockGetHostTimeClock()
    private var snapRequested = false
    private var focus = CGPoint(x: 0.5, y: 0.5)
    private var previewShape: OutputShape = .vertical
    private var clipStamp = ""

    private static let settingsKey = "settings2"

    override init() {
        let saved = UserDefaults.standard.data(forKey: CameraEngine.settingsKey)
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
        if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: CameraEngine.settingsKey) }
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

    // MARK: Which cameras to run

    static func usable(_ l: Lens) -> Lens { l.device != nil ? l : .wide }

    static func firstShape(_ s: CaptureSettings) -> OutputShape {
        OutputShape.allCases.first { s.shapes.contains($0) } ?? .vertical
    }

    /// Every camera the current settings ask for.
    static func wantedLenses(_ s: CaptureSettings) -> [Lens] {
        if !s.dual && s.selfie { return [.front] }
        var set = Set<Lens>()
        for shape in s.shapes { set.insert(usable(s.config(shape).lens)) }
        if s.dual {
            set.insert(.front)
            if set == [.front] { set.insert(.wide) }
        }
        return Lens.allCases.filter { set.contains($0) }
    }

    /// The one camera to use when only one can run.
    static func soloLens(_ s: CaptureSettings) -> Lens {
        if !s.dual && s.selfie { return .front }
        return usable(s.config(firstShape(s)).lens)
    }

    /// Whether this iPhone can run these cameras at the same time.
    static func supportsTogether(_ lenses: [Lens]) -> Bool {
        let devs = lenses.compactMap { $0.device }
        guard devs.count == lenses.count else { return false }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified)
        return discovery.supportedMultiCamDeviceSets.contains { set in devs.allSatisfy { set.contains($0) } }
    }

    /// For each file: which camera feed is the big picture and which (if any) is the inset.
    private struct Plan {
        var main: [OutputShape: String] = [:]
        var sub: [OutputShape: String] = [:]
        var raw: [String] = []
    }

    private func makePlan(_ s: CaptureSettings) -> Plan {
        var p = Plan()
        if solo || running.count < 2 {
            for shape in s.shapes { p.main[shape] = "solo" }
            return p
        }
        let backs = running.filter { $0 != .front }
        for shape in s.shapes {
            let want = CameraEngine.usable(s.config(shape).lens)
            var main = running.contains(want) ? want : (backs.first ?? running[0])
            var sub: Lens? = nil
            if s.dual {
                sub = main == .front ? backs.first : (running.contains(.front) ? .front : nil)
                if s.swap, let other = sub { sub = main; main = other }
            }
            p.main[shape] = main.rawValue
            if let sub { p.sub[shape] = sub.rawValue }
        }
        if s.separateFiles { p.raw = running.map(\.rawValue) }
        return p
    }

    // MARK: Session setup

    func configureSession() {
        let s = settings
        sessionQueue.async { [self] in
            teardown()
            let wanted = CameraEngine.wantedLenses(s)
            var note: String?
            var built = false
            if wanted.count > 1 {
                if multiCamSupported, CameraEngine.supportsTogether(wanted), buildMulti(wanted, s) {
                    built = true
                } else if s.dual, wanted.count > 2 {
                    // Too many cameras: keep the first file's lens plus the selfie camera.
                    let primary = CameraEngine.soloLens(s)
                    let pair: [Lens] = primary == .front ? [.wide, .front] : [primary, .front]
                    if multiCamSupported, CameraEngine.supportsTogether(pair), buildMulti(pair, s) {
                        built = true
                        note = "This iPhone can't run all those cameras at once, so every file uses \(primary.label) with the selfie inset."
                    }
                }
                if !built {
                    note = multiCamSupported
                        ? "This iPhone can't run those cameras together, so every file uses \(CameraEngine.soloLens(s).label)."
                        : "This iPhone runs one camera at a time (two at once needs iPhone XS, XR or newer)."
                }
            }
            if !built, !buildSolo(CameraEngine.soloLens(s), s) {
                say("The camera couldn't start.")
                return
            }
            if let note { say(note) }
            session?.startRunning()
            updateDeviceUI()
        }
    }

    private func teardown() {
        guard let old = session else { return }
        old.stopRunning()
        old.beginConfiguration()
        old.connections.forEach { old.removeConnection($0) }
        old.inputs.forEach { old.removeInput($0) }
        old.outputs.forEach { old.removeOutput($0) }
        old.commitConfiguration()
        session = nil
        devices = [:]
        videoOutputs = []
    }

    private func newVideoOutput() -> AVCaptureVideoDataOutput {
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: dataQueue)
        return out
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

    /// Largest multi-cam format no wider than `maxWidth`, preferring 4:3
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

    private func addAudio(to ss: AVCaptureSession, multi: Bool, _ s: CaptureSettings) {
        guard s.audio, let mic = AVCaptureDevice.default(for: .audio),
              let micIn = try? AVCaptureDeviceInput(device: mic), ss.canAddInput(micIn) else { return }
        audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
        if multi {
            ss.addInputWithNoConnections(micIn)
            guard ss.canAddOutput(audioOutput) else { return }
            ss.addOutputWithNoConnections(audioOutput)
            if let port = micIn.ports.first(where: { $0.mediaType == .audio }) {
                let c = AVCaptureConnection(inputPorts: [port], output: audioOutput)
                if ss.canAddConnection(c) { ss.addConnection(c) }
            }
        } else {
            ss.addInput(micIn)
            if ss.canAddOutput(audioOutput) { ss.addOutput(audioOutput) }
        }
    }

    /// Several cameras at once (back lenses and/or selfie), one video output each.
    private func buildMulti(_ lenses: [Lens], _ s: CaptureSettings) -> Bool {
        let ms = AVCaptureMultiCamSession()
        ms.beginConfiguration()
        var keys: [ObjectIdentifier: String] = [:]
        var devs: [String: AVCaptureDevice] = [:]
        var outs: [AVCaptureVideoDataOutput] = []

        func abandon() -> Bool {
            ms.commitConfiguration()
            session = ms
            teardown()
            return false
        }

        for lens in lenses {
            guard let d = lens.device,
                  let input = try? AVCaptureDeviceInput(device: d), ms.canAddInput(input) else { return abandon() }
            ms.addInputWithNoConnections(input)
            let out = newVideoOutput()
            guard ms.canAddOutput(out) else { return abandon() }
            ms.addOutputWithNoConnections(out)
            guard let port = input.ports(for: .video, sourceDeviceType: d.deviceType, sourceDevicePosition: d.position).first
            else { return abandon() }
            let c = AVCaptureConnection(inputPorts: [port], output: out)
            guard ms.canAddConnection(c) else { return abandon() }
            ms.addConnection(c)
            orient(c, front: lens == .front, mirror: s.mirrorFront)
            keys[ObjectIdentifier(out)] = lens.rawValue
            devs[lens.rawValue] = d
            outs.append(out)
        }
        addAudio(to: ms, multi: true, s)

        // The cameras share one hardware budget: step the resolution down until it fits.
        var chosen: Int32 = 0
        for width: Int32 in [Int32(s.long), 1280, 640] {
            var formatsOK = true
            for d in devs.values {
                guard let f = multiCamFormat(d, maxWidth: width, fps: s.fps),
                      (try? d.lockForConfiguration()) != nil else { formatsOK = false; break }
                d.activeFormat = f
                setFrameRate(d, s.fps)
                d.unlockForConfiguration()
            }
            if formatsOK && ms.hardwareCost <= 1.0 { chosen = width; break }
        }
        guard chosen > 0 else { return abandon() }
        ms.commitConfiguration()

        session = ms
        devices = devs
        videoOutputs = outs
        let clock = ms.synchronizationClock ?? CMClockGetHostTimeClock()
        dataQueue.async {
            self.running = lenses
            self.solo = false
            self.outputKeys = keys
            self.frames = [:]
            self.syncClock = clock
        }
        let names = lenses.map(\.label).joined(separator: " + ")
        let dual = s.dual && lenses.contains(.front)
        DispatchQueue.main.async {
            self.dualRunning = dual
            self.cameraNote = "Running \(names) together, up to \(chosen) pixels wide."
        }
        return true
    }

    /// One camera.
    private func buildSolo(_ lens: Lens, _ s: CaptureSettings) -> Bool {
        guard let cam = lens.device ?? Lens.wide.device else { return false }
        let ss = AVCaptureSession()
        ss.beginConfiguration()
        let preset: AVCaptureSession.Preset = s.long >= 1920 ? .hd1920x1080 : .hd1280x720
        ss.sessionPreset = ss.canSetSessionPreset(preset) ? preset : .high
        guard let input = try? AVCaptureDeviceInput(device: cam), ss.canAddInput(input) else {
            ss.commitConfiguration(); return false
        }
        ss.addInput(input)
        let out = newVideoOutput()
        guard ss.canAddOutput(out) else { ss.commitConfiguration(); return false }
        ss.addOutput(out)
        if let c = out.connection(with: .video) { orient(c, front: cam.position == .front, mirror: s.mirrorFront) }
        if (try? cam.lockForConfiguration()) != nil { setFrameRate(cam, s.fps); cam.unlockForConfiguration() }
        addAudio(to: ss, multi: false, s)
        ss.commitConfiguration()

        session = ss
        devices = ["solo": cam]
        videoOutputs = [out]
        let key = ObjectIdentifier(out)
        let clock = ss.synchronizationClock ?? CMClockGetHostTimeClock()
        dataQueue.async {
            self.running = [lens]
            self.solo = true
            self.outputKeys = [key: "solo"]
            self.frames = [:]
            self.syncClock = clock
        }
        DispatchQueue.main.async {
            self.dualRunning = false
            self.cameraNote = "One camera running: \(lens.label)."
        }
        return true
    }

    private var controlDevice: AVCaptureDevice? {
        devices["solo"] ?? devices[Lens.wide.rawValue] ?? devices.values.first { $0.position == .back } ?? devices.values.first
    }

    private func updateDeviceUI() {
        let d = controlDevice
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
        if state == .idle {
            settings.selfie.toggle()
            return
        }
        guard state == .recording || state == .paused else { return }
        // Switch camera mid-recording by swapping the input on the running session.
        let s = settings
        let back: Lens = { let l = CameraEngine.usable(s.config(CameraEngine.firstShape(s)).lens); return l == .front ? .wide : l }()
        sessionQueue.async { [self] in
            guard let ss = session, !(ss is AVCaptureMultiCamSession), let current = devices["solo"] else {
                say("Switching cameras mid-recording works when every file uses the same camera.")
                return
            }
            let next: Lens = current.position == .front ? back : .front
            guard let cam = next.device, let newIn = try? AVCaptureDeviceInput(device: cam) else { return }
            ss.beginConfiguration()
            for i in ss.inputs {
                if let di = i as? AVCaptureDeviceInput, di.device.hasMediaType(.video) { ss.removeInput(di) }
            }
            if ss.canAddInput(newIn) { ss.addInput(newIn) }
            if let c = videoOutputs.first?.connection(with: .video) { orient(c, front: next == .front, mirror: s.mirrorFront) }
            ss.commitConfiguration()
            devices["solo"] = cam
            updateDeviceUI()
            DispatchQueue.main.async {
                // Remember the camera without rebuilding the session.
                self.skipReconfigure = true
                self.settings.selfie = next == .front
                self.skipReconfigure = false
            }
        }
    }

    func toggleTorch() {
        let on = !torchOn
        sessionQueue.async {
            guard let d = self.controlDevice, d.hasTorch, (try? d.lockForConfiguration()) != nil else { return }
            d.torchMode = on ? .on : .off
            d.unlockForConfiguration()
            DispatchQueue.main.async { self.torchOn = on }
        }
    }

    func setZoom(_ z: CGFloat) {
        zoom = z
        sessionQueue.async {
            guard let d = self.controlDevice, (try? d.lockForConfiguration()) != nil else { return }
            d.videoZoomFactor = max(1, min(z, d.activeFormat.videoMaxZoomFactor))
            d.unlockForConfiguration()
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
                self.pauseStarted = .invalid
                self.paused = false
                self.recording = true
            }
        } catch {
            message = "Recording couldn't start."
            state = .idle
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
            dataQueue.async {
                self.paused = true
                self.pauseStarted = CMClockGetTime(self.syncClock)
            }
        } else if state == .paused {
            state = .recording
            if let p = pausedAt { pausedTotal += Date().timeIntervalSince(p) }
            pausedAt = nil
            dataQueue.async {
                if self.pauseStarted.isValid {
                    self.pauseOffset = self.pauseOffset + (CMClockGetTime(self.syncClock) - self.pauseStarted)
                }
                self.pauseStarted = .invalid
                self.paused = false
            }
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

    private func compose(_ shape: OutputShape, _ p: Plan, _ s: CaptureSettings, size: CGSize) -> CIImage {
        let main = p.main[shape].flatMap { frames[$0] }
        let sub = p.sub[shape].flatMap { frames[$0] }
        return Compositor.compose(main: main, sub: sub, size: size, layout: s.layout,
                                  corner: s.corner, insetScale: s.insetScale,
                                  focus: shape == previewShape ? focus : CGPoint(x: 0.5, y: 0.5),
                                  zoom: s.config(shape).zoom)
    }

    private func handleVideo(_ sample: CMSampleBuffer, key: String) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        frames[key] = CIImage(cvPixelBuffer: pixels)
        let s = live
        let p = makePlan(s)

        // Each file is written when a frame from its own main camera arrives.
        if recording && !paused {
            let t = CMSampleBufferGetPresentationTimeStamp(sample) - pauseOffset
            if p.raw.contains(key) { writeRaw(sample, key: key) }
            for (shape, w) in writers where p.main[shape] == key {
                w.append(image: compose(shape, p, s, size: w.size), at: t, context: ciContext)
            }
        }

        let primary = s.shapes.contains(previewShape) ? previewShape : CameraEngine.firstShape(s)
        guard p.main[primary] == key else { return }
        if snapRequested {
            snapRequested = false
            takePhotos(p, s)
        }
        renderPreview(p, s, primary)
    }

    private func renderPreview(_ p: Plan, _ s: CaptureSettings, _ primary: OutputShape) {
        frameCount += 1
        let pSize = primary.size(long: 960)
        let main = ciContext.createCGImage(compose(primary, p, s, size: pSize), from: CGRect(origin: .zero, size: pSize))

        var thumbImage: CGImage?
        let other = OutputShape.allCases.first { s.shapes.contains($0) && $0 != primary }
        if let other, frameCount % 3 == 0 {
            let tSize = other.size(long: 320)
            thumbImage = ciContext.createCGImage(compose(other, p, s, size: tSize), from: CGRect(origin: .zero, size: tSize))
        }
        let hasOther = other != nil
        DispatchQueue.main.async {
            self.preview = main
            if let thumbImage { self.thumb = thumbImage } else if !hasOther { self.thumb = nil }
        }
    }

    private func writeRaw(_ sample: CMSampleBuffer, key: String) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        if rawWriters[key] == nil {
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            let name = Lens(rawValue: key)?.fileName ?? key
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(clipStamp)-\(name).mp4")
            rawWriters[key] = try? Recorder(url: url, size: size, fps: live.fps, audio: live.audio)
        }
        guard let shifted = sample.shifted(by: pauseOffset) else { return }
        rawWriters[key]?.append(video: shifted)
    }

    private func handleAudio(_ sample: CMSampleBuffer) {
        guard recording, !paused, let shifted = sample.shifted(by: pauseOffset) else { return }
        for w in writers.values { w.append(audio: shifted) }
        for w in rawWriters.values { w.append(audio: shifted) }
    }

    private func takePhotos(_ p: Plan, _ s: CaptureSettings) {
        var urls: [URL] = []
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = "DualCam-photo-" + fmt.string(from: Date())
        for shape in OutputShape.allCases where s.shapes.contains(shape) {
            let frame = compose(shape, p, s, size: shape.size(long: s.long))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(stamp)-\(shape.rawValue).jpg")
            if let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let data = ciContext.jpegRepresentation(
                   of: frame, colorSpace: cs,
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
        } else if let key = outputKeys[ObjectIdentifier(output)] {
            handleVideo(sampleBuffer, key: key)
        }
    }
}
