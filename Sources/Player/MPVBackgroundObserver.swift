import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Reports when the app goes to the background and when it is active again after that.
/// Control Center, a banner or a ringing call only make it inactive.
@MainActor
final class MPVBackgroundObserver: NSObject {

    private let onChange: @MainActor (_ isInBackground: Bool) -> Void
    private var wasInBackground = false

    init(
        center: NotificationCenter = .default,
        background: Notification.Name,
        active: Notification.Name,
        onChange: @escaping @MainActor (_ isInBackground: Bool) -> Void
    ) {
        self.onChange = onChange
        super.init()
        center.addObserver(self, selector: #selector(didEnterBackground), name: background, object: nil)
        center.addObserver(self, selector: #selector(didBecomeActive), name: active, object: nil)
    }

    #if canImport(UIKit)
    convenience init(onChange: @escaping @MainActor (_ isInBackground: Bool) -> Void) {
        self.init(
            background: UIApplication.didEnterBackgroundNotification,
            active: UIApplication.didBecomeActiveNotification,
            onChange: onChange
        )
        if UIApplication.shared.applicationState == .background {
            didEnterBackground()
        }
    }
    #endif

    @objc
    private func didEnterBackground() {
        wasInBackground = true
        onChange(true)
    }

    @objc
    private func didBecomeActive() {
        guard wasInBackground else { return }

        wasInBackground = false
        onChange(false)
    }
}
