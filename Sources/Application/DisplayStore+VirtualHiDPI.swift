import CoreGraphics
import Foundation

// MARK: - Разблокировка 2K / QHD (2560×1440) и Ultrawide (3440×1440) на Apple Silicon

extension DisplayStore {
    public var canManageVirtualHiDPI: Bool {
        guard let device = effectivePhysicalDevice, !device.isBuiltin else { return false }
        return true
    }

    public var canManageSystemOverride: Bool {
        guard let device = effectivePhysicalDevice, !device.isBuiltin else { return false }
        return true
    }

    public var isBuiltinSelected: Bool {
        effectivePhysicalDevice?.isBuiltin ?? false
    }

    /// Определяет нативное физическое разрешение и доступные частоты выбранного монитора.
    func nativeResolutionForSelectedDisplay() -> (width: Int, height: Int, primaryFreq: Double, additionalFreqs: [Double]) {
        let spec = ModeResolver.nativePanelSpec(in: availableModes, fallbackMode: currentMode)
        if let vNative = virtualHiDPIService.nativeResolution(for: selectedDisplayID) {
            return (vNative.width, vNative.height, spec.primaryFreq, spec.additionalFreqs)
        }
        return spec
    }

    /// Мгновенно включает или выключает виртуальный HiDPI-фреймбуфер (`CGVirtualDisplay` + аппаратный Mirroring).
    public func toggleVirtualHiDPI() {
        guard let device = effectivePhysicalDevice else { return }
        lastError = nil
        statusMessage = nil

        if device.isBuiltin {
            lastError = L("Virtual HiDPI is unavailable for the built-in MacBook display")
            return
        }

        if virtualHiDPIService.isVirtualHiDPIActive(for: selectedDisplayID) {
            preferencesStore.setVirtualHiDPIEnabled(false, for: device)
            if let physicalID = virtualHiDPIService.disableVirtualHiDPI(for: selectedDisplayID) {
                selectedDisplayID = physicalID
            }
            isVirtualHiDPIActive = false
            statusMessage = L("Virtual HiDPI buffer disabled")
            refreshDisplays()
            return
        }

        let native = nativeResolutionForSelectedDisplay()
        if let vDisplayID = virtualHiDPIService.enableVirtualHiDPI(
            for: device,
            nativeWidth: native.width,
            nativeHeight: native.height,
            refreshRate: native.primaryFreq,
            additionalRefreshRates: native.additionalFreqs
        ) {
            preferencesStore.setVirtualHiDPIEnabled(true, for: device)
            // Помечаем дисплей как уже восстановленный, чтобы refreshDisplays() не вызывал
            // промежуточное переключение на сохранённый режим до выбора preferredInitialModeForVirtualDisplay.
            restoredDisplayIDs.insert(device.persistentIdentifier)
            selectedDisplayID = vDisplayID
            isVirtualHiDPIActive = true
            refreshDisplays()

            // Если экран остался в нативном 100% разрешении (где 1pt = 1px без суперсэмплинга),
            // сразу переключаем виртуальный дисплей на сохранённый или оптимальный (~80%) HiDPI-режим (например 2752×1152 для 3440×1440).
            if let targetMode = preferredInitialModeForVirtualDisplay(
                device: device,
                nativeWidth: native.width,
                nativeHeight: native.height
            ), targetMode.id != currentMode?.id {
                if hardwareClient.setDisplayMode(targetMode.id, for: vDisplayID) {
                    let key = ModeKey(mode: targetMode)
                    preferencesStore.addVerifiedModeKey(key, for: device)
                    preferencesStore.setPreferredModeKey(key, for: device)
                    refreshModes(invalidateCache: true)
                }
            }

            if let active = currentMode {
                statusMessage = L("✓ Virtual HiDPI active (%d×%d)", active.width, active.height)
            } else {
                statusMessage = L("✓ Virtual 2K/Ultrawide HiDPI enabled")
            }
        } else {
            lastError = L("Failed to create virtual HiDPI buffer")
        }
    }

    private func preferredInitialModeForVirtualDisplay(
        device: DisplayDevice,
        nativeWidth: Int,
        nativeHeight: Int
    ) -> DisplayMode? {
        // 1. Если у пользователя уже сохранён промежуточный HiDPI-режим (< нативного), используем его
        if let saved = preferencesStore.preferredModeKey(for: device),
           saved.isHiDPI,
           (saved.width < nativeWidth || saved.height < nativeHeight),
           let matched = ModeResolver.findMode(matching: saved, in: availableModes) {
            return matched
        }

        // 2. Иначе выбираем оптимальное (~80%) HiDPI-разрешение с настоящим суперсэмплингом (2752×1152 для 3440×1440, 2048×1152 для 2560×1440)
        if let recommended = CustomHiDPISpec.preferredHiDPIResolution(
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight
        ) {
            return hidpiModes.first(where: {
                $0.width == recommended.logicalWidth && $0.height == recommended.logicalHeight
            }) ?? availableModes.first(where: {
                $0.isHiDPI && $0.width == recommended.logicalWidth && $0.height == recommended.logicalHeight
            })
        }

        return nil
    }

    /// Устанавливает или удаляет системный профиль `scale-resolutions` в `/Library/Displays/Contents/Resources/Overrides`.
    public func toggleSystemOverride() async {
        guard let device = effectivePhysicalDevice, !isInstallingOverride else { return }
        lastError = nil
        statusMessage = nil

        if device.isBuiltin {
            lastError = L("System Override profile is unavailable for the built-in MacBook display")
            return
        }

        isInstallingOverride = true
        defer { isInstallingOverride = false }

        do {
            if overrideInstaller.isOverrideInstalled(for: device) {
                try await overrideInstaller.removeOverride(for: device)
                hasInstalledSystemOverride = false
                statusMessage = L("✓ System profile removed (reconnect display)")
            } else {
                let native = nativeResolutionForSelectedDisplay()
                try await overrideInstaller.installOverride(
                    for: device,
                    nativeWidth: native.width,
                    nativeHeight: native.height
                )
                hasInstalledSystemOverride = true
                statusMessage = L("✓ HiDPI profile installed (reconnect display)")
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func cleanupOnTerminate() {
        virtualHiDPIService.disableAll()
    }
}
