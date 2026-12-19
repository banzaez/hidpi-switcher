import CoreGraphics
import Foundation
import os

private let revertLog = Logger(subsystem: "com.local.HiDpiSwitcher", category: "DisplayStore.RevertTimer")

// MARK: - Безопасный откат (Revert Timer)

extension DisplayStore {
    public func confirmPendingMode() {
        cancelRevertTimer(confirm: true)
    }

    public func revertPendingMode() {
        guard let safeMode = previousSafeMode else {
            cancelRevertTimer(confirm: false)
            return
        }
        let targetDisplayID = pendingRevertDisplayID ?? selectedDisplayID
        cancelRevertTimer(confirm: false)
        preferredRefreshRate = safeMode.freq
        _ = hardwareClient.setDisplayMode(safeMode.id, for: targetDisplayID)
        refreshModes()
    }

    func startRevertTimer(from safeMode: DisplayMode) {
        revertTimerTask?.cancel()
        if previousSafeMode == nil {
            previousSafeMode = safeMode
            pendingRevertDisplayID = selectedDisplayID
        }
        pendingRevertSeconds = revertTimeoutSeconds
        revertPresenter?.showRevertDialog(store: self)

        let seconds = revertTimeoutSeconds
        revertTimerTask = Task { [weak self] in
            for remaining in stride(from: seconds - 1, through: 0, by: -1) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if remaining > 0 {
                    self.pendingRevertSeconds = remaining
                } else {
                    revertLog.notice("Таймер подтверждения истёк, откат к режиму \(safeMode.width)x\(safeMode.height)")
                    self.revertPendingMode()
                }
            }
        }
    }

    func cancelRevertTimer(confirm: Bool) {
        revertTimerTask?.cancel()
        revertTimerTask = nil
        if confirm, let currentMode, let device = effectivePhysicalDevice {
            let key = ModeKey(mode: currentMode)
            preferencesStore.addVerifiedModeKey(key, for: device)
            preferencesStore.setPreferredModeKey(key, for: device)
        }
        pendingRevertSeconds = nil
        previousSafeMode = nil
        pendingRevertDisplayID = nil
        revertPresenter?.dismissRevertDialog()
    }
}
