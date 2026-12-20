import AVKit
import SwiftUI

struct ContentView: View {
    @StateObject private var cam = CameraEngine()
    @State private var showSettings = false
    @State private var showLibrary = false
    @State private var focus = CGPoint(x: 0.5, y: 0.5)
    @State private var dragFrom = CGPoint(x: 0.5, y: 0.5)

    private var busy: Bool { cam.state != .idle }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                stage
                if cam.maxZoom > 1.01 { zoomBar }
                bottomBar
            }
            if let msg = cam.message {
                VStack {
                    Text(msg)
                        .font(.subheadline)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 12)
                        .padding(.top, 60)
                        .onTapGesture { cam.message = nil }
                    Spacer()
                }
                .task(id: msg) {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if cam.message == msg { cam.message = nil }
                }
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden(busy)
        .onAppear { cam.start() }
        .sheet(isPresented: $showSettings) { SettingsView(cam: cam) }
        .sheet(isPresented: $showLibrary) { LibraryView(cam: cam) }
    }

    // MARK: Top

    private var topBar: some View {
        HStack(spacing: 10) {
            Picker("Mode", selection: $cam.settings.dual) {
                Text("One camera").tag(false)
                Text("Front + back").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 240)
            .disabled(busy || !cam.multiCamSupported)
            .opacity(busy ? 0.3 : 1)

            Spacer()

            if cam.state == .recording || cam.state == .paused {
                Text((cam.state == .paused ? "Paused " : "") + timeString(cam.elapsed))
                    .font(.subheadline.monospacedDigit().bold())
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(cam.state == .paused ? Color.gray : Color.red, in: RoundedRectangle(cornerRadius: 7))
            }
            if cam.torchAvailable {
                roundButton(cam.torchOn ? "bolt.fill" : "bolt.slash", label: "Flash", on: cam.torchOn) { cam.toggleTorch() }
            }
            roundButton("gearshape", label: "Settings") { showSettings = true }
                .disabled(busy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Preview

    private var stage: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                if let img = cam.preview {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 4)
                            .onChanged { v in
                                let x = dragFrom.x - v.translation.width / geo.size.width
                                let y = dragFrom.y + v.translation.height / geo.size.height
                                focus = CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
                                cam.setFocus(focus)
                            }
                            .onEnded { _ in dragFrom = focus })
                        .onTapGesture(count: 2) {
                            focus = CGPoint(x: 0.5, y: 0.5); dragFrom = focus; cam.setFocus(focus)
                        }
                } else {
                    ProgressView().tint(.white)
                        .frame(width: geo.size.width, height: geo.size.height)
                }

                if let t = cam.thumb, let other = cam.orderedShapes.first(where: { $0 != cam.primaryShape }) {
                    Image(decorative: t, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(width: other == .vertical ? 72 : 128)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 2))
                        .overlay(alignment: .bottomLeading) {
                            Text(other.label).font(.caption2.bold())
                                .padding(.horizontal, 4).padding(.vertical, 2)
                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                                .padding(4)
                        }
                        .padding(10)
                        .onTapGesture {
                            cam.setPrimary(other)
                            focus = CGPoint(x: 0.5, y: 0.5); dragFrom = focus
                        }
                        .accessibilityLabel("Show \(other.label)")
                }

                if cam.state == .countdown {
                    Text("\(cam.countdownLeft)")
                        .font(.system(size: 120, weight: .heavy))
                        .shadow(radius: 12)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
        }
    }

    private var zoomBar: some View {
        HStack {
            Text("1×").font(.caption)
            Slider(value: Binding(get: { cam.zoom }, set: { cam.setZoom($0) }), in: 1...cam.maxZoom)
                .tint(.yellow)
            Text(String(format: "%.1f×", cam.zoom)).font(.caption.monospacedDigit()).frame(width: 40)
        }
        .padding(.horizontal, 24)
    }

    // MARK: Bottom

    private var bottomBar: some View {
        HStack {
            HStack(spacing: 12) {
                if cam.state == .recording || cam.state == .paused {
                    roundButton(cam.state == .paused ? "play.fill" : "pause.fill",
                                label: cam.state == .paused ? "Resume" : "Pause") { cam.togglePause() }
                } else {
                    roundButton("play.rectangle", label: "Recordings") { showLibrary = true }
                        .overlay(alignment: .topTrailing) {
                            if !cam.clips.isEmpty {
                                Text("\(cam.clips.count)").font(.caption2.bold())
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(.red, in: Capsule())
                                    .offset(x: 4, y: -4)
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button { cam.toggleRecord() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                    RoundedRectangle(cornerRadius: busy ? 8 : 30)
                        .fill(.red)
                        .frame(width: busy ? 30 : 60, height: busy ? 30 : 60)
                        .animation(.easeInOut(duration: 0.2), value: busy)
                }
            }
            .accessibilityLabel(busy ? "Stop" : "Record")
            .disabled(cam.state == .finishing)

            HStack(spacing: 12) {
                roundButton("camera", label: "Photo") { cam.snapPhoto() }
                roundButton("arrow.triangle.2.circlepath.camera",
                            label: cam.dualRunning ? "Swap cameras" : "Switch camera") { cam.flip() }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func roundButton(_ symbol: String, label: String, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(on ? Color.yellow : Color.white.opacity(0.14), in: Circle())
                .foregroundStyle(on ? Color.black : Color.white)
        }
        .accessibilityLabel(label)
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var cam: CameraEngine
    @Environment(\.dismiss) private var dismiss

    private func shapeBinding(_ shape: OutputShape) -> Binding<Bool> {
        Binding(get: { cam.settings.shapes.contains(shape) },
                set: { on in
                    if on { cam.settings.shapes.insert(shape) }
                    else if cam.settings.shapes.count > 1 { cam.settings.shapes.remove(shape) }
                })
    }

    private func lensBinding(_ shape: OutputShape) -> Binding<Lens> {
        Binding(get: { cam.settings.config(shape).lens },
                set: { lens in
                    var c = cam.settings.config(shape)
                    c.lens = lens
                    cam.settings.setConfig(shape, c)
                })
    }

    private func zoomBinding(_ shape: OutputShape) -> Binding<CGFloat> {
        Binding(get: { cam.settings.config(shape).zoom },
                set: { z in
                    var c = cam.settings.config(shape)
                    c.zoom = z
                    cam.settings.setConfig(shape, c)
                })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(OutputShape.allCases) { shape in
                        Toggle(shape.label, isOn: shapeBinding(shape))
                        if cam.settings.shapes.contains(shape) {
                            Picker(selection: lensBinding(shape)) {
                                ForEach(cam.availableLenses) { Text($0.label).tag($0) }
                            } label: { Text("Camera").padding(.leading, 16) }
                            Picker(selection: zoomBinding(shape)) {
                                ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { z in
                                    Text(String(format: "%g×", z)).tag(CGFloat(z))
                                }
                            } label: { Text("Zoom").padding(.leading, 16) }
                        }
                    }
                    Toggle("Each camera as its own file too", isOn: $cam.settings.separateFiles)
                } header: { Text("Files from every take") } footer: {
                    Text("Every ticked shape is saved as its own video from the same take, each with its own camera and zoom, for example ultra wide for horizontal and main for vertical. Two back lenses at once needs an iPhone that can run them together (iPhone 11 or newer should). With Front + back on, every file also gets the selfie inset. Drag on the preview to reframe, double-tap to re-centre.")
                }

                Section("Front + back") {
                    Picker("Layout", selection: $cam.settings.layout) {
                        ForEach(DualLayout.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Small window", selection: $cam.settings.corner) {
                        ForEach(InsetCorner.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Small window size", selection: $cam.settings.insetScale) {
                        Text("Small").tag(CGFloat(0.26))
                        Text("Medium").tag(CGFloat(0.34))
                        Text("Large").tag(CGFloat(0.44))
                    }
                    Toggle("Selfie camera as the big picture", isOn: $cam.settings.swap)
                }

                Section("Quality") {
                    Picker("Resolution", selection: $cam.settings.long) {
                        Text("720p").tag(1280)
                        Text("1080p").tag(1920)
                    }
                    Picker("Frame rate", selection: $cam.settings.fps) {
                        Text("24").tag(24)
                        Text("30").tag(30)
                        Text("60 (one camera)").tag(60)
                    }
                }

                Section("Recording") {
                    Picker("Countdown", selection: $cam.settings.countdown) {
                        Text("Off").tag(0)
                        Text("3 s").tag(3)
                        Text("10 s").tag(10)
                    }
                    Toggle("Record sound", isOn: $cam.settings.audio)
                    Toggle("Mirror the selfie camera", isOn: $cam.settings.mirrorFront)
                    Toggle("Save to Photos automatically", isOn: $cam.settings.saveToPhotos)
                }

                Section("This iPhone") {
                    Text("Lenses: " + cam.availableLenses.map(\.label).joined(separator: ", "))
                    Text(cam.multiCamSupported ? "Front + back at once: supported" : "Front + back at once: not supported (needs iPhone XS, XR or newer)")
                    if !cam.cameraNote.isEmpty { Text(cam.cameraNote) }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Recordings

struct LibraryView: View {
    @ObservedObject var cam: CameraEngine
    @Environment(\.dismiss) private var dismiss
    @State private var playing: Clip?

    var body: some View {
        NavigationStack {
            List {
                if cam.clips.isEmpty {
                    Text("Nothing recorded yet.").foregroundStyle(.secondary)
                }
                ForEach(cam.clips) { clip in
                    HStack {
                        Image(systemName: clip.isPhoto ? "photo" : "film")
                        Text(clip.name).font(.footnote).lineLimit(2)
                        Spacer()
                        ShareLink(item: clip.url) { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { if !clip.isPhoto { playing = clip } }
                }
                .onDelete { idx in
                    for i in idx { try? FileManager.default.removeItem(at: cam.clips[i].url) }
                    cam.clips.remove(atOffsets: idx)
                }
            }
            .navigationTitle("Recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if !cam.clips.isEmpty {
                    ToolbarItem(placement: .navigationBarLeading) {
                        ShareLink(items: cam.clips.map(\.url)) { Text("Share all") }
                    }
                }
            }
            .sheet(item: $playing) { clip in
                VideoPlayer(player: AVPlayer(url: clip.url)).ignoresSafeArea()
            }
        }
    }
}
