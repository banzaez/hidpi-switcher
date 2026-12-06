import CoreGraphics
import Foundation
import Observation
import os

private let log = Logger(subsystem: "com.local.HiDpiSwitcher", category: "DisplayStore")

/// Презентер системного диалогового окна подтверждения смены режима.
@MainActor
public protocol RevertDialogPresenter: AnyObject {
    func showRevertDialog(store: DisplayStore)
    func dismissRevertDialog()
}

/// Реактивное хранилище состояния дисплеев, частот, избранных пресетов, виртуального 2K/Ultrawide HiDPI и безопасного отката (Swift 6 / 2026).
@Observable
@MainActor
public final class DisplayStore {
    public private(set) var connectedDisplays: [DisplayDevice] = []
    public private(set) var selectedDisplayID: CGDirectDisplayID
    public private(set) var availableModes: [DisplayMode] = []
    public private(set) var hidpiModes: [DisplayMode] = []
    public private(set) var standardModes: [DisplayMode] = []
    public private(set) var availableRefreshRates: [DisplayMode] = []
    public private(set) var favoriteModes: [DisplayMode] = []
    public private(set) var currentMode: DisplayMode?
    public private(set) var isHiDPIActive: Bool = false
    public private(set) var isVirtualHiDPIActive: Bool = false
    public private(set) var hasInstalledSystemOverride: Bool = false
    public private(set) var isInstallingOverride: Bool = false

    /// Оставшееся время (в секундах) до автоматического отката непроверенного видеорежима.
    public private(set) var pendingRevertSeconds: Int?
    public private(set) var previousSafeMode: DisplayMode?
    public let revertTimeoutSeconds: Int

    @ObservationIgnored
    public var revertPresenter: (any RevertDialogPresenter)?

    public var autoRestoreSavedMode: Bool {
        didSet {
            preferencesStore.autoRestoreSavedMode = autoRestoreSavedMode
        }
    }

    public var globalHotKeysEnabled: Bool {
        didSet {
            preferencesStore.globalHotKeysEnabled = globalHotKeysEnabled
            hotKeyService.setEnabled(globalHotKeysEnabled)
        }
    }

    public var showAllResolutions: Bool {
        didSet {
            preferencesStore.showAllResolutions = showAllResolutions
            refreshModes()
        }
    }

    public var alwaysConfirmModeChanges: Bool {
        didSet {
            preferencesStore.alwaysConfirmModeChanges = alwaysConfirmModeChanges
        }
    }

    public var lastError: String?
    public var statusMessage: String?

    public var selectedDevice: DisplayDevice? {
        connectedDisplays.first(where: { $0.id == selectedDisplayID })
    }

    /// Физическое устройство для выбранного экрана (возвращает исходный монитор, даже если активен виртуальный HiDPI-буфер).
    public var effectivePhysicalDevice: DisplayDevice? {
        virtualHiDPIService.physicalDevice(for: selectedDisplayID) ?? selectedDevice
    }

    public var isCurrentModeFavorite: Bool {
        guard let currentMode else { return false }
        let key = ModeKey(mode: currentMode)
        return favoriteModes.contains { ModeKey(mode: $0) == key }
    }

    @ObservationIgnored
    private let hardwareClient: DisplayHardwareClientProtocol
    @ObservationIgnored
    private let preferencesStore: DisplayPreferencesStoreProtocol
    @ObservationIgnored
    private let hotKeyService: GlobalHotKeyServiceProtocol
    @ObservationIgnored
    private let virtualHiDPIService: VirtualHiDPIServiceProtocol
    @ObservationIgnored
    private let overrideInstaller: DisplayOverrideInstallerProtocol
    @ObservationIgnored
    private var monitorTask: Task<Void, Never>?
    @ObservationIgnored
    private var debounceTask: Task<Void, Never>?
    @ObservationIgnored
    private var revertTimerTask: Task<Void, Never>?
    @ObservationIgnored
    private var pendingRevertDisplayID: CGDirectDisplayID?
    @ObservationIgnored
    private var restoredDisplayIDs: Set<String> = []
    /// Частота, явно выбранная пользователем; применяется при смене разрешения, если она доступна.
    @ObservationIgnored
    private var preferredRefreshRate: Int?
    /// Кэш сырых видеорежимов текущего монитора для устранения повторных CGS-вызовов при переключении режима/фильтра.
    @ObservationIgnored
    private var cachedRawModes: (displayID: CGDirectDisplayID, modes: [DisplayMode])?
    @ObservationIgnored
    private var hasResolvedInitialDisplay: Bool

    public init(
        hardwareClient: DisplayHardwareClientProtocol = LiveDisplayHardwareClient(),
        preferencesStore: DisplayPreferencesStoreProtocol = UserDefaultsDisplayPreferencesStore(),
        hotKeyService: GlobalHotKeyServiceProtocol = CarbonGlobalHotKeyService(),
        virtualHiDPIService: VirtualHiDPIServiceProtocol = LiveVirtualHiDPIService(),
        overrideInstaller: DisplayOverrideInstallerProtocol = SystemDisplayOverrideInstaller(),
        revertTimeoutSeconds: Int = 10,
        revertPresenter: (any RevertDialogPresenter)? = nil
    ) {
        self.hardwareClient = hardwareClient
        self.preferencesStore = preferencesStore
        self.hotKeyService = hotKeyService
        self.virtualHiDPIService = virtualHiDPIService
        self.overrideInstaller = overrideInstaller
        self.revertTimeoutSeconds = revertTimeoutSeconds
        self.revertPresenter = revertPresenter
        let savedDisplayID = preferencesStore.preferredDisplayID
        self.hasResolvedInitialDisplay = savedDisplayID != nil
        self.selectedDisplayID = savedDisplayID ?? CGMainDisplayID()
        self.autoRestoreSavedMode = preferencesStore.autoRestoreSavedMode
        self.globalHotKeysEnabled = preferencesStore.globalHotKeysEnabled
        self.showAllResolutions = preferencesStore.showAllResolutions
        self.alwaysConfirmModeChanges = preferencesStore.alwaysConfirmModeChanges

        setupHotKeys()
        refreshDisplays()
        startMonitoringReconfiguration()
    }

    deinit {
        monitorTask?.cancel()
        debounceTask?.cancel()
        revertTimerTask?.cancel()
    }

    private func setupHotKeys() {
        hotKeyService.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleHiDPIOrRevert:
                if self.pendingRevertSeconds != nil {
                    self.revertPendingMode()
                } else {
                    self.toggleHiDPI()
                }
            case .cycleFavorites:
                self.cycleFavoriteModes()
            }
        }
        hotKeyService.setEnabled(globalHotKeysEnabled)
    }

    private func startMonitoringReconfiguration() {
        let events = hardwareClient.reconfigurationEvents()
        monitorTask = Task { [weak self] in
            for await _ in events {
                guard !Task.isCancelled, let self else { break }
                self.scheduleDebouncedRefresh()
            }
        }
    }

    /// Коалесценция множественных системных уведомлений CoreGraphics в единое обновление UI.
    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let self else { return }
            self.refreshDisplays()
        }
    }

    public func selectDisplay(_ id: CGDirectDisplayID) {
        guard selectedDisplayID != id else { return }
        if pendingRevertSeconds != nil {
            revertPendingMode()
        }
        hasResolvedInitialDisplay = true
        preferredRefreshRate = nil
        cachedRawModes = nil
        selectedDisplayID = id
        preferencesStore.preferredDisplayID = id
        lastError = nil
        statusMessage = nil
        refreshModes()
    }

    /// Скрывает дублирующийся физический slave-экран, когда для него активен виртуальный HiDPI-дисплей,
    /// и перенаправляет `selectedDisplayID` с физического ID на виртуальный.
    private func filterActiveDisplays(_ rawDevices: [DisplayDevice]) -> [DisplayDevice] {
        let activeIDs = Set(rawDevices.map(\.id))
        return rawDevices.filter { device in
            if let vID = virtualHiDPIService.virtualDisplayID(for: device.id),
               vID != device.id,
               activeIDs.contains(vID) {
                if selectedDisplayID == device.id {
                    selectedDisplayID = vID
                }
                return false
            }
            return true
        }
    }

    public func refreshDisplays() {
        var rawDevices = hardwareClient.activeDisplays()
        guard !rawDevices.isEmpty else { return }

        // Очищаем «осиротевшие» виртуальные дисплеи, если физический монитор был отключён
        let rawIDs = Set(rawDevices.map(\.id))
        var disabledOrphaned = false
        for physicalID in virtualHiDPIService.activePhysicalDisplayIDs() where !rawIDs.contains(physicalID) {
            virtualHiDPIService.disableVirtualHiDPI(for: physicalID)
            disabledOrphaned = true
        }
        if disabledOrphaned {
            rawDevices = hardwareClient.activeDisplays()
            guard !rawDevices.isEmpty else { return }
        }

        let devices = filterActiveDisplays(rawDevices)

        if pendingRevertSeconds != nil {
            let revertTargetID = pendingRevertDisplayID ?? selectedDisplayID
            if !devices.contains(where: { $0.id == revertTargetID }) {
                cancelRevertTimer(confirm: false)
            }
        }

        let activePersistentIDs = Set(devices.map {
            (virtualHiDPIService.physicalDevice(for: $0.id) ?? $0).persistentIdentifier
        })
        restoredDisplayIDs.formIntersection(activePersistentIDs)

        if devices != connectedDisplays {
            connectedDisplays = devices
        }

        if !hasResolvedInitialDisplay || !devices.contains(where: { $0.id == selectedDisplayID }) {
            let savedID = preferencesStore.preferredDisplayID.map {
                virtualHiDPIService.virtualDisplayID(for: $0) ?? $0
            }
            let preferred = devices.first(where: { $0.id == savedID })
                ?? devices.first(where: { !$0.isBuiltin })
                ?? devices.first(where: { $0.isMain })
                ?? devices.first
            if let newID = preferred?.id {
                selectedDisplayID = newID
            }
            hasResolvedInitialDisplay = true
        }

        refreshModes(invalidateCache: true)
        restoreSavedModesIfNeeded(for: devices)
    }

    public func refreshModes(invalidateCache: Bool = false) {
        if invalidateCache {
            cachedRawModes = nil
        }
        let currentID = hardwareClient.currentModeID(for: selectedDisplayID)
        let rawModes: [DisplayMode]
        if let cached = cachedRawModes, cached.displayID == selectedDisplayID {
            rawModes = cached.modes
        } else {
            let fetched = hardwareClient.allModes(for: selectedDisplayID)
            cachedRawModes = (selectedDisplayID, fetched)
            rawModes = fetched
        }
        let minEdge = showAllResolutions ? 0 : ModeResolver.defaultMinimumLongEdge
        let virtualNative = virtualHiDPIService.nativeResolution(for: selectedDisplayID)

        let catalog = ModeResolver.buildCatalog(
            rawModes: rawModes,
            currentModeID: currentID,
            minimumLongEdge: minEdge,
            preferredFrequency: preferredRefreshRate,
            maxLogicalWidth: virtualNative?.width,
            maxLogicalHeight: virtualNative?.height
        )
        if preferredRefreshRate == nil {
            preferredRefreshRate = catalog.currentMode?.freq
        }

        if availableModes != catalog.availableModes {
            availableModes = catalog.availableModes
        }
        if hidpiModes != catalog.hidpiModes {
            hidpiModes = catalog.hidpiModes
        }
        if standardModes != catalog.standardModes {
            standardModes = catalog.standardModes
        }
        if availableRefreshRates != catalog.availableRefreshRates {
            availableRefreshRates = catalog.availableRefreshRates
        }
        if currentMode != catalog.currentMode {
            currentMode = catalog.currentMode
        }
        let active = catalog.currentMode?.isHiDPI ?? false
        if isHiDPIActive != active {
            isHiDPIActive = active
        }

        isVirtualHiDPIActive = virtualHiDPIService.isVirtualHiDPIActive(for: selectedDisplayID)
        if let device = effectivePhysicalDevice {
            hasInstalledSystemOverride = overrideInstaller.isOverrideInstalled(for: device)
        } else {
            hasInstalledSystemOverride = false
        }

        if pendingRevertSeconds == nil,
           let current = catalog.currentMode,
           let device = effectivePhysicalDevice {
            preferencesStore.addVerifiedModeKey(ModeKey(mode: current), for: device)
        }

        refreshFavoritesList()
    }

    private func refreshFavoritesList() {
        guard let device = effectivePhysicalDevice else {
            favoriteModes = []
            return
        }
        let favKeys = preferencesStore.favoriteModeKeys(for: device)
        let resolved = favKeys.compactMap { ModeResolver.findMode(matching: $0, in: availableModes) }
        if favoriteModes != resolved {
            favoriteModes = resolved
        }
    }

    /// Автоматическое применение сохранённого режима и виртуального HiDPI-буфера при старте приложения или подключении монитора.
    private func restoreSavedModesIfNeeded(for devices: [DisplayDevice]) {
        guard autoRestoreSavedMode, pendingRevertSeconds == nil else { return }

        for device in devices {
            let physical = virtualHiDPIService.physicalDevice(for: device.id) ?? device
            let pid = physical.persistentIdentifier
            guard !restoredDisplayIDs.contains(pid) else { continue }
            restoredDisplayIDs.insert(pid)

            var targetDisplayID = device.id

            // Если для физического монитора был включён виртуальный HiDPI-буфер — поднимаем его автоматически
            if !device.isBuiltin,
               preferencesStore.isVirtualHiDPIEnabled(for: physical),
               !virtualHiDPIService.isVirtualHiDPIActive(for: physical.id) {
                let raw = hardwareClient.allModes(for: physical.id)
                let spec = ModeResolver.nativePanelSpec(in: raw)

                if let vID = virtualHiDPIService.enableVirtualHiDPI(
                    for: physical,
                    nativeWidth: spec.width,
                    nativeHeight: spec.height,
                    refreshRate: spec.primaryFreq,
                    additionalRefreshRates: spec.additionalFreqs
                ) {
                    if selectedDisplayID == physical.id {
                        selectedDisplayID = vID
                    }
                    targetDisplayID = vID
                    isVirtualHiDPIActive = true
                    cachedRawModes = nil
                    let updatedDevices = filterActiveDisplays(hardwareClient.activeDisplays())
                    if !updatedDevices.isEmpty, updatedDevices != connectedDisplays {
                        connectedDisplays = updatedDevices
                    }
                    if targetDisplayID == selectedDisplayID {
                        refreshModes(invalidateCache: true)
                    }
                }
            }

            guard let savedKey = preferencesStore.preferredModeKey(for: physical) else { continue }
            let vNative = virtualHiDPIService.nativeResolution(for: targetDisplayID)
            let modes = targetDisplayID == selectedDisplayID
                ? availableModes
                : ModeResolver.buildCatalog(
                    rawModes: hardwareClient.allModes(for: targetDisplayID),
                    currentModeID: hardwareClient.currentModeID(for: targetDisplayID),
                    minimumLongEdge: 0,
                    maxLogicalWidth: vNative?.width,
                    maxLogicalHeight: vNative?.height
                ).availableModes

            guard let targetMode = ModeResolver.findMode(matching: savedKey, in: modes) else { continue }
            let currentID = hardwareClient.currentModeID(for: targetDisplayID)
            guard targetMode.id != currentID else { continue }

            if hardwareClient.setDisplayMode(targetMode.id, for: targetDisplayID) {
                preferencesStore.addVerifiedModeKey(ModeKey(mode: targetMode), for: physical)
                if targetDisplayID == selectedDisplayID {
                    refreshModes(invalidateCache: true)
                }
            }
        }
    }

    // MARK: - Переключение режимов и безопасный откат (Revert Timer)

    public func toggleHiDPI() {
        guard let current = currentMode,
              let target = ModeResolver.findToggleTarget(from: current, in: availableModes) else {
            return
        }
        setMode(target)
    }

    /// Переключает частоту обновления (Hz) строго для ТЕКУЩЕГО разрешения и типа (HiDPI / Low-Res).
    public func setRefreshRate(_ targetFreq: Int) {
        guard let current = currentMode else { return }
        guard current.freq != targetFreq else { return }

        // Ищем режим строго с такой же геометрией и плотностью (HiDPI / 1x)
        guard let targetMode = availableModes.first(where: {
            $0.width == current.width &&
            $0.height == current.height &&
            $0.isHiDPI == current.isHiDPI &&
            $0.freq == targetFreq
        }) else {
            lastError = L("Refresh rate %d Hz is unavailable for %d×%d", targetFreq, current.width, current.height)
            log.error("setRefreshRate: frequency \(targetFreq)Hz not found for \(current.width)x\(current.height) (HiDPI: \(current.isHiDPI))")
            return
        }

        preferredRefreshRate = targetFreq
        setMode(targetMode)
    }

    /// Применяет избранный пресет; его частота становится предпочтительной.
    public func selectFavorite(_ mode: DisplayMode) {
        preferredRefreshRate = mode.freq
        setMode(mode)
    }

    public func setMode(_ mode: DisplayMode) {
        guard mode.id != currentMode?.id else { return }
        let previous = currentMode

        guard hardwareClient.setDisplayMode(mode.id, for: selectedDisplayID) else {
            lastError = L("Failed to apply %d×%d mode", mode.width, mode.height)
            log.error("setDisplayMode failed for mode ID \(mode.id) (\(mode.width)x\(mode.height))")
            return
        }

        lastError = nil
        statusMessage = nil
        currentMode = mode
        isHiDPIActive = mode.isHiDPI

        if let device = effectivePhysicalDevice {
            let modeKey = ModeKey(mode: mode)
            let isVerified = preferencesStore.verifiedModeKeys(for: device).contains(modeKey)
            let shouldConfirm = alwaysConfirmModeChanges || !isVerified

            if shouldConfirm && revertTimeoutSeconds > 0, let previous {
                startRevertTimer(from: previous)
            } else {
                cancelRevertTimer(confirm: false)
                preferencesStore.setPreferredModeKey(modeKey, for: device)
                preferencesStore.addVerifiedModeKey(modeKey, for: device)
            }
        }

        refreshModes()
    }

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

    private func startRevertTimer(from safeMode: DisplayMode) {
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
                    log.notice("Таймер подтверждения истёк, откат к режиму \(safeMode.width)x\(safeMode.height)")
                    self.revertPendingMode()
                }
            }
        }
    }

    private func cancelRevertTimer(confirm: Bool) {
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

    // MARK: - Избранные пресеты (Favorites)

    public func toggleCurrentModeFavorite() {
        guard let currentMode, let device = effectivePhysicalDevice else { return }
        let key = ModeKey(mode: currentMode)
        var keys = preferencesStore.favoriteModeKeys(for: device)
        if let idx = keys.firstIndex(of: key) {
            keys.remove(at: idx)
        } else {
            keys.append(key)
            preferencesStore.addVerifiedModeKey(key, for: device)
        }
        preferencesStore.setFavoriteModeKeys(keys, for: device)
        refreshFavoritesList()
    }

    public func cycleFavoriteModes() {
        guard let device = effectivePhysicalDevice else { return }
        let favKeys = preferencesStore.favoriteModeKeys(for: device)
        guard let next = ModeResolver.nextFavoriteMode(from: currentMode, favorites: favKeys, in: availableModes) else {
            return
        }
        selectFavorite(next)
    }

    // MARK: - Разблокировка 2K / QHD (2560×1440) и Ultrawide (3440×1440) на Apple Silicon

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

    /// Подсказывает пользователю включить виртуальный 2K / Ultrawide HiDPI, если у внешнего монитора нет рабочих промежуточных HiDPI-режимов.
    public var needsVirtualHiDPIHint: Bool {
        guard currentMode != nil, !isBuiltinSelected, !isVirtualHiDPIActive else { return false }
        let native = nativeResolutionForSelectedDisplay()
        return !ModeResolver.hasIntermediateHiDPIModes(
            in: availableModes,
            nativeWidth: native.width,
            nativeHeight: native.height
        )
    }

    /// Определяет нативное физическое разрешение и доступные частоты выбранного монитора.
    private func nativeResolutionForSelectedDisplay() -> (width: Int, height: Int, primaryFreq: Double, additionalFreqs: [Double]) {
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
