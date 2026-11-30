#if DEBUG && canImport(llama)
// Opt-in Debug pilot (scripts/dev/local-llama.md): the iPhone's start-up of the shared local cleanup engine
// (Apps/Shared/LocalCleanup/): the armed microphone keeps the model loaded; a memory warning drops it.
import Foundation
import LegatoAppServices
import Observation
import UIKit

extension LocalPilot {
    func start(microphone: MicrophoneHost) {
        guard !started else { return }
        started = true
        isArmed = { [weak microphone] in microphone?.isArmed ?? false }
        observeArming(microphone)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LocalPilot.shared.unload(reason: "memoryWarning") }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LocalPilot.shared.scheduleIdleUnloadIfUnarmed() }
        }
        if microphone.isArmed, LocalPilotSetting.isSelected { preload(reason: "armed") }
    }

    private func observeArming(_ microphone: MicrophoneHost) {
        withObservationTracking { _ = microphone.isArmed } onChange: { [weak microphone] in
            Task { @MainActor in
                guard let microphone else { return }
                LocalPilot.shared.armingChanged()
                LocalPilot.shared.observeArming(microphone)
            }
        }
    }
}
#endif
