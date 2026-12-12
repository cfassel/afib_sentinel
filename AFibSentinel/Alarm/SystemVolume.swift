import AVFoundation
import MediaPlayer
import UIKit

/// Reads and sets the phone's media volume.
///
/// iOS has no public API to set the volume. The slider inside an `MPVolumeView` is the long-standing
/// workaround used by alarm apps: fine for a personal build, though App Review may object to it.
/// The view sits off-screen in the key window; create it in the foreground (night start) so the
/// slider exists by the time an alarm needs it.
final class SystemVolume {
    private var volumeView: MPVolumeView?

    /// Current media volume, 0–1.
    var current: Float { AVAudioSession.sharedInstance().outputVolume }

    func prepare() {
        guard volumeView == nil || volumeView?.window == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
        let view = volumeView ?? MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 100, height: 40))
        view.alpha = 0.01
        if let window, view.superview == nil { window.addSubview(view) }
        volumeView = view
    }

    func set(_ value: Float) {
        prepare()
        guard let slider = volumeView?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.setValue(max(0, min(1, value)), animated: false)
        slider.sendActions(for: .valueChanged)
    }
}
