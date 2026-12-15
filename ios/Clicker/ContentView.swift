import SwiftUI

struct ContentView: View {
    @StateObject private var clicker = BluetoothClicker()
    @StateObject private var volume = VolumeButtons()
    @AppStorage("useVolumeButtons") private var useVolumeButtons = true
    @Environment(\.scenePhase) private var scenePhase

    @State private var timerStart: Date?
    @State private var toast: String?
    /// Slide-to-adjust: steps already sent during the current drag, and whether one is going on
    /// (so the drag doesn't also flip slides).
    @State private var slideSteps = 0
    @State private var sliding = false
    /// Where the finger is on the video position bar while dragging (0…1).
    @State private var scrubbing: Double?
    @State private var panSent = CGSize.zero
    @State private var lastPan = Date.distantPast
    /// Pops up when the Mac can't be found for a few seconds.
    @State private var showMacReminder = false
    @State private var reminderTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 14) {
            header

            if let toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Palette.surface))
                    .transition(.opacity)
            } else if clicker.macFrozen {
                frozenBanner
            } else if clicker.status != .connected {
                connectionHint
            }

            // Primary: next slide
            Tile(tint: .accent, prominent: true, action: { send(.next, .heavy) }) {
                VStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 64, weight: .bold))
                    Text("Next")
                        .font(.title2.weight(.semibold))
                }
            }
            .frame(maxHeight: .infinity)

            // Secondary: back + video
            HStack(spacing: 14) {
                Tile(tint: .neutral, action: { send(.prev) }) {
                    Label("Back", systemImage: "chevron.left")
                        .font(.title3.weight(.semibold))
                }
                Tile(tint: .video, action: { send(.playPause) }) {
                    Label("Play / Pause", systemImage: "playpause.fill")
                        .font(.title3.weight(.semibold))
                }
            }
            .frame(height: clicker.video == nil ? 96 : 80)

            if let video = clicker.video {
                videoControls(video)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            VStack(spacing: 10) {
                soundControls
                brightnessControls
                zoomControls
            }

            // Rarely used
            HStack(spacing: 10) {
                SmallTile(icon: "backward.end.fill", title: "Start") { send(.start) }
                SmallTile(icon: "snowflake",
                          title: clicker.macFrozen ? "Unfreeze" : "Freeze",
                          active: clicker.macFrozen) { send(.freeze) }
                SmallTile(icon: "forward.end.fill", title: "End") { send(.end) }
                SmallTile(icon: "xmark", title: "Exit") { send(.exit) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .foregroundStyle(.white)
        .background(Palette.background.ignoresSafeArea())
        .background(HiddenVolumeView(view: volume.volumeView).frame(width: 1, height: 1))
        .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { g in
            if !sliding, abs(g.translation.width) > abs(g.translation.height) {
                send(g.translation.width < 0 ? .next : .prev)
            }
        })
        .onAppear {
            volume.onUp = { send(.next) }
            volume.onDown = { send(.prev) }
            if useVolumeButtons { volume.start() }
            armMacReminder()
        }
        .onChange(of: clicker.status) { _, status in
            if status == .connected { reminderTask?.cancel(); showMacReminder = false } else { armMacReminder() }
        }
        .alert("Mac not found", isPresented: $showMacReminder) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Open Clicker Receiver on your Mac: press ⌘ Space, type “Clicker Receiver” and press Return.\n\nAlso check that Bluetooth is on and the Mac is nearby.")
        }
        .animation(.easeOut(duration: 0.25), value: clicker.video == nil)
        .onChange(of: useVolumeButtons) { _, on in on ? volume.start() : volume.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { volume.reactivate(); armMacReminder() }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            timerPill
            Spacer()
            statusPill
            volumeButtonsToggle
        }
        .padding(.top, 4)
    }

    /// Tap to start, tap again to stop and reset.
    private var timerPill: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            timerStart = timerStart == nil ? Date() : nil
        } label: {
            HStack(spacing: 6) {
                Image(systemName: timerStart == nil ? "timer" : "stop.fill")
                    .font(.footnote.weight(.semibold))
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(elapsed(at: ctx.date))
                        .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .foregroundStyle(timerStart == nil ? Color.white.opacity(0.7) : .white)
            .background(Capsule().fill(timerStart == nil ? Palette.surface : Palette.recording))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(timerStart == nil ? "Start timer" : "Stop timer")
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(statusText).font(.footnote.weight(.medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Capsule().fill(Palette.surface))
    }

    /// One tap switches whether the iPhone's volume buttons change slides.
    private var volumeButtonsToggle: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            useVolumeButtons.toggle()
            withAnimation { toast = useVolumeButtons ? "Volume buttons change slides" : "Volume buttons off" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation { toast = nil } }
        } label: {
            Image(systemName: "button.vertical.left.press")
                .font(.body.weight(.semibold))
                .foregroundStyle(useVolumeButtons ? .black : .white.opacity(0.6))
                .frame(width: 36, height: 36)
                .background(Circle().fill(useVolumeButtons ? Color.white : Palette.surface))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Volume buttons change slides")
        .accessibilityValue(useVolumeButtons ? "On" : "Off")
    }

    /// The audience sees a still image; the presenter can keep working. Tap to unfreeze.
    private var frozenBanner: some View {
        Button { send(.freeze) } label: {
            HStack(spacing: 8) {
                Image(systemName: "snowflake")
                Text("Big screen frozen")
                    .font(.footnote.weight(.semibold))
                Spacer(minLength: 0)
                Text("Tap to unfreeze")
                    .font(.footnote)
                    .opacity(0.75)
            }
            .foregroundStyle(.black)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.frozen))
        }
        .buttonStyle(.plain)
    }

    private var connectionHint: some View {
        HStack(spacing: 10) {
            Image(systemName: "laptopcomputer")
            Text(hintText)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white.opacity(0.75))
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surface))
    }

    // MARK: Sound

    private var soundControls: some View {
        HStack(spacing: 0) {
            soundButton("speaker.minus.fill", label: "Volume down") { send(.volumeDown) }

            // Tap to mute, slide left/right to change the volume.
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: clicker.macMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                    Text(volumeText)
                        .font(.system(.subheadline, design: .rounded).weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(clicker.macMuted ? Palette.recording : .white)
                levelMeter(clicker.macVolume, dimmed: clicker.macMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { send(.mute) }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Mac volume. Tap to mute, slide to change.")
            .accessibilityAddTraits(.isButton)

            soundButton("speaker.plus.fill", label: "Volume up") { send(.volumeUp) }
        }
        .frame(height: 58)
        .simultaneousGesture(slider(up: .volumeUp, down: .volumeDown))
        .background(RoundedRectangle(cornerRadius: 20).fill(Palette.surface))
    }

    // MARK: Video position

    /// Shown while a video is on the Mac's screen: drag to any moment, or ±10 s.
    private func videoControls(_ v: BluetoothClicker.Video) -> some View {
        HStack(spacing: 0) {
            soundButton("gobackward.10", label: "Back 10 seconds") { send(.back10) }
            VStack(spacing: 6) {
                let shown = scrubbing ?? (v.duration > 0 ? Double(v.current) / Double(v.duration) : 0)
                HStack {
                    Text(clock(Int(shown * Double(v.duration))))
                    Spacer()
                    Text(clock(v.duration)).foregroundStyle(.white.opacity(0.6))
                }
                .font(.system(.caption, design: .rounded).weight(.semibold).monospacedDigit())
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule().fill(Palette.videoTint).frame(width: geo.size.width * shown)
                        Circle().fill(.white).frame(width: 14, height: 14)
                            .offset(x: geo.size.width * shown - 7)
                    }
                    .frame(height: 6)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            sliding = true
                            scrubbing = max(0, min(1, g.location.x / geo.size.width))
                        }
                        .onEnded { _ in
                            if let f = scrubbing {
                                let k = Int((f * 1000).rounded())
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred(); clicker.send(.seek, [UInt8(k >> 8), UInt8(k & 0xFF)])
                            }
                            // Keep showing the chosen spot until the Mac reports the new position.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { scrubbing = nil }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { sliding = false }
                        })
                }
                .frame(height: 18)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Video position")
            .accessibilityValue("\(clock(v.current)) of \(clock(v.duration))")
            soundButton("goforward.10", label: "Forward 10 seconds") { send(.forward10) }
        }
        .frame(height: 64)
        .background(RoundedRectangle(cornerRadius: 20).fill(Palette.surface))
    }

    private func clock(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Zoom

    /// Zooms into the big screen. While zoomed, drag the middle to move around; tap it to stop.
    private var zoomControls: some View {
        HStack(spacing: 0) {
            soundButton("minus.magnifyingglass", label: "Zoom out") { send(.zoomOut) }
            VStack(spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: clicker.macZoom > 1 ? "hand.draw.fill" : "magnifyingglass").font(.caption)
                    Text(clicker.macZoom > 1 ? String(format: "%.1f×", clicker.macZoom) : "Zoom")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold).monospacedDigit())
                }
                Text(clicker.macZoom > 1 ? "Drag to move · tap to stop" : "Big screen")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { if clicker.macZoom > 1 { send(.zoomOff) } }
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { g in
                    guard clicker.macZoom > 1 else { return }
                    sliding = true
                    // Send the movement since the last send, about 30 times a second.
                    guard Date().timeIntervalSince(lastPan) > 0.033 else { return }
                    let dx = max(-127, min(127, g.translation.width - panSent.width))
                    let dy = max(-127, min(127, g.translation.height - panSent.height))
                    guard abs(dx) >= 1 || abs(dy) >= 1 else { return }
                    clicker.send(.pan, [UInt8(bitPattern: Int8(dx)), UInt8(bitPattern: Int8(dy))])
                    panSent.width += dx
                    panSent.height += dy
                    lastPan = Date()
                }
                .onEnded { _ in
                    panSent = .zero
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { sliding = false }
                })
            .accessibilityLabel(clicker.macZoom > 1 ? "Zoomed in. Tap to stop zooming." : "Zoom")
            soundButton("plus.magnifyingglass", label: "Zoom in") { send(.zoomIn) }
        }
        .frame(height: 58)
        .background(RoundedRectangle(cornerRadius: 20)
            .fill(clicker.macZoom > 1 ? Palette.zoomed : Palette.surface))
    }

    // MARK: Brightness

    /// The Mac's built-in screen. External monitors and projectors can't be dimmed.
    private var brightnessControls: some View {
        HStack(spacing: 0) {
            soundButton("sun.min.fill", label: "Screen darker") { send(.brightnessDown) }
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "sun.max.fill").font(.caption)
                    Text(clicker.macBrightness.map { "\($0)%" } ?? "Mac screen")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold).monospacedDigit())
                }
                levelMeter(clicker.macBrightness, dimmed: false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            soundButton("sun.max.fill", label: "Screen brighter") { send(.brightnessUp) }
        }
        .frame(height: 58)
        .simultaneousGesture(slider(up: .brightnessUp, down: .brightnessDown))
        .background(RoundedRectangle(cornerRadius: 20).fill(Palette.surface))
    }

    /// Slide a finger left/right anywhere on the bar: one step (about 6%) per 14 points,
    /// with a tick you can feel for each step.
    private func slider(up: BluetoothClicker.Command, down: BluetoothClicker.Command) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { g in
                guard abs(g.translation.width) > abs(g.translation.height) || sliding else { return }
                sliding = true
                let target = Int(g.translation.width / 14)
                while slideSteps != target {
                    send(target > slideSteps ? up : down, .soft)
                    slideSteps += target > slideSteps ? 1 : -1
                }
            }
            .onEnded { _ in
                slideSteps = 0
                // After the page's swipe-for-slides check has seen it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { sliding = false }
            }
    }

    private func levelMeter(_ value: Int?, dimmed: Bool) -> some View {
        GeometryReader { geo in
            let level = CGFloat(value ?? 0) / 100
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(dimmed ? Color.white.opacity(0.3) : Color.white)
                    .frame(width: geo.size.width * level)
                    .animation(.easeOut(duration: 0.2), value: level)
            }
        }
        .frame(width: 130, height: 6)
    }

    private func soundButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3)
                .frame(width: 72)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFade())
        .accessibilityLabel(label)
    }

    // MARK: Helpers

    /// If the Mac still isn't connected a few seconds from now, show the reminder (once per wait).
    private func armMacReminder() {
        reminderTask?.cancel()
        guard clicker.status != .connected else { return }
        reminderTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, clicker.status == .waiting, scenePhase == .active else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            showMacReminder = true
        }
    }

    private func send(_ c: BluetoothClicker.Command,
                      _ feel: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        UIImpactFeedbackGenerator(style: feel).impactOccurred()
        clicker.send(c)
    }

    private func elapsed(at now: Date) -> String {
        guard let timerStart else { return "00:00" }
        let s = Int(now.timeIntervalSince(timerStart))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    private var volumeText: String {
        guard let v = clicker.macVolume else { return "Mac sound" }
        return clicker.macMuted ? "Muted" : "\(v)%"
    }

    private var statusText: String {
        switch clicker.status {
        case .starting: "Starting…"
        case .bluetoothOff: "Bluetooth off"
        case .unauthorized: "No Bluetooth access"
        case .waiting: "Searching"
        case .connected: "Connected"
        }
    }

    private var hintText: String {
        switch clicker.status {
        case .bluetoothOff: "Turn on Bluetooth to connect to your Mac."
        case .unauthorized: "Allow Bluetooth for Clicker in Settings."
        default: "Open Clicker Receiver on your Mac to connect."
        }
    }

    private var statusColor: Color {
        switch clicker.status {
        case .connected: .green
        case .waiting, .starting: .orange
        default: .red
        }
    }
}

// MARK: - Styling

private enum Palette {
    static let background = Color(red: 0.05, green: 0.05, blue: 0.07)
    static let surface = Color.white.opacity(0.08)
    static let recording = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let frozen = Color(red: 0.62, green: 0.86, blue: 1.0)
    static let videoTint = Color(red: 1.0, green: 0.62, blue: 0.2)
    static let zoomed = Color(red: 0.2, green: 0.32, blue: 0.62)
}

private enum TileTint {
    case accent, neutral, video

    var fill: AnyShapeStyle {
        switch self {
        case .accent:
            AnyShapeStyle(LinearGradient(colors: [Color(red: 0.25, green: 0.52, blue: 1.0),
                                                  Color(red: 0.12, green: 0.33, blue: 0.92)],
                                         startPoint: .top, endPoint: .bottom))
        case .neutral: AnyShapeStyle(Color.white.opacity(0.1))
        case .video: AnyShapeStyle(Color(red: 1.0, green: 0.58, blue: 0.2).opacity(0.9))
        }
    }
}

private struct Tile<Content: View>: View {
    let tint: TileTint
    var prominent = false
    let action: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Button(action: action) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(TileStyle(fill: tint.fill, radius: prominent ? 32 : 24))
    }
}

private struct TileStyle: ButtonStyle {
    let fill: AnyShapeStyle
    let radius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color.white.opacity(configuration.isPressed ? 0.15 : 0)))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

private struct SmallTile: View {
    let icon: String
    let title: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.body.weight(.semibold)).frame(height: 22)
                Text(title).font(.caption2.weight(.medium)).opacity(active ? 1 : 0.65)
            }
            .foregroundStyle(active ? .black : .white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(TileStyle(fill: AnyShapeStyle(active ? Color.white : Palette.surface), radius: 18))
        .frame(height: 62)
    }
}

private struct PressFade: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.4 : 1)
    }
}
