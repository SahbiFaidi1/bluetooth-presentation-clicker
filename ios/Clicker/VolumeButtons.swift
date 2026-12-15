import AVFoundation
import MediaPlayer
import SwiftUI

/// Turns the iPhone's volume buttons into next/back. It watches the system volume
/// and resets it to the middle after each press, so the buttons never run out of
/// range. A hidden MPVolumeView keeps the volume overlay from popping up.
final class VolumeButtons: NSObject, ObservableObject {
    var onUp: () -> Void = {}
    var onDown: () -> Void = {}

    let volumeView = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private let session = AVAudioSession.sharedInstance()
    private var observation: NSKeyValueObservation?
    private let middle: Float = 0.5

    func start() {
        guard observation == nil else { return }
        try? session.setCategory(.ambient, options: [.mixWithOthers])
        try? session.setActive(true)
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self, let v = change.newValue else { return }
            DispatchQueue.main.async { self.volumeChanged(to: v) }
        }
        setVolume(middle)
    }

    func stop() {
        observation = nil
    }

    /// Call when the app comes back to the foreground; iOS drops the audio session in the background.
    func reactivate() {
        guard observation != nil else { return }
        try? session.setActive(true)
        setVolume(middle)
    }

    private func volumeChanged(to v: Float) {
        if abs(v - middle) < 0.01 { return } // our own reset
        v > middle ? onUp() : onDown()
        setVolume(middle)
    }

    private func setVolume(_ v: Float) {
        let slider = volumeView.subviews.compactMap { $0 as? UISlider }.first
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { slider?.value = v }
    }
}

/// Puts the (nearly invisible) MPVolumeView in the view hierarchy.
struct HiddenVolumeView: UIViewRepresentable {
    let view: MPVolumeView
    func makeUIView(context: Context) -> MPVolumeView {
        view.alpha = 0.01
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
