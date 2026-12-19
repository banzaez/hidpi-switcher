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
    public internal(set) var selectedDisplayID: CGDirectDisplayID
    public private(set) var availableModes: [DisplayMode] = []
    public private(set) var hidpiModes: [DisplayMode] = []
    public private(set) var standardModes: [DisplayMode] = []
    public private(set) var availableRefreshRates: [DisplayMode] = []
    public internal(set) var favoriteModes: [DisplayMode] = []
    public private(set) var currentMode: DisplayMode?
    public private(set) var isHiDPIActive: Bool = false
    public internal(set) var isVirtualHiDPIActive: Bool = false
    public internal(set) var hasInstalledSystemOverride: Bool = false
    public internal(set) var isInstallingOverride: Bool = false
    public private(set) var needsVirtualHiDPIHint: Bool = false
    public internal(set) var isCurrentModeFavorite: Bool = false

    /// Оставшееся время (в секундах) до автоматического отката непроверенного видеорежима.
    public internal(set) var pendingRevertSeconds: Int?
    public internal(set) var previousSafeMode: DisplayMode?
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

    @ObservationIgnored
    let hardwareClient: DisplayHardwareClientProtocol
    @ObservationIgnored
    let preferencesStore: DisplayPreferencesStoreProtocol
    @ObservationIgnored
    private let hotKeyService: GlobalHotKeyServiceProtocol
    @ObservationIgnored
    let virtualHiDPIService: VirtualHiDPIServiceProtocol
    @ObservationIgnored
    let overrideInstaller: DisplayOverrideInstallerProtocol
    @ObservationIgnored
    private var monitorTask: Task<Void, Never>?
    @ObservationIgnored
    private var debounceTask: Task<Void, Never>?
    @ObservationIgnored
    var revertTimerTask: Task<Void, Never>?
    @ObservationIgnored
    var pendingRevertDisplayID: CGDirectDisplayID?
    @ObservationIgnored
    var restoredDisplayIDs: Set<String> = []
    /// Частота, явно выбранная пользователем; применяется при смене разрешения, если она доступна.
    @ObservationIgnored
    var preferredRefreshRate: Int?
    /// Кэш сырых видеорежимов текущего монитора для устранения повторных CGS-вызовов при переключении режима/фильтра.
    @ObservationIgnored
    private var cachedRawModes: (displayID: CGDirectDisplayID, modes: [DisplayMode])?
    @ObservationIgnored
    private var lastOverrideCheckedDeviceID: String?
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
            let pid = device.persistentIdentifier
            if invalidateCache || lastOverrideCheckedDeviceID != pid {
                hasInstalledSystemOverride = overrideInstaller.isOverrideInstalled(for: device)
                lastOverrideCheckedDeviceID = pid
            }
        } else {
            hasInstalledSystemOverride = false
            lastOverrideCheckedDeviceID = nil
        }

        let newHint: Bool
        if currentMode != nil, !isBuiltinSelected, !isVirtualHiDPIActive {
            let native = nativeResolutionForSelectedDisplay()
            newHint = !ModeResolver.hasIntermediateHiDPIModes(
                in: availableModes,
                nativeWidth: native.width,
                nativeHeight: native.height
            )
        } else {
            newHint = false
        }
        if needsVirtualHiDPIHint != newHint {
            needsVirtualHiDPIHint = newHint
        }

        if pendingRevertSeconds == nil,
           let current = catalog.currentMode,
           let device = effectivePhysicalDevice {
            preferencesStore.addVerifiedModeKey(ModeKey(mode: current), for: device)
        }

        refreshFavoritesList()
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
                let raw: [DisplayMode]
                if let cached = cachedRawModes, cached.displayID == physical.id {
                    raw = cached.modes
                } else {
                    raw = hardwareClient.allModes(for: physical.id)
                }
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

        applySelectedModeFastPath(mode)
    }

    /// Быстро обновляет зависимое состояние для уже известного режима из `availableModes`
    /// без повторной полной пересборки каталога (`ModeResolver.buildCatalog`).
    private func applySelectedModeFastPath(_ mode: DisplayMode) {
        guard availableModes.contains(where: { $0.id == mode.id }) else {
            refreshModes()
            return
        }

        let rates = availableModes.filter {
            $0.width == mode.width && $0.height == mode.height && $0.isHiDPI == mode.isHiDPI
        }
        if availableRefreshRates != rates {
            availableRefreshRates = rates
        }

        if mode.isHiDPI {
            if let idx = hidpiModes.firstIndex(where: { $0.width == mode.width && $0.height == mode.height }) {
                if hidpiModes[idx].id != mode.id {
                    hidpiModes[idx] = mode
                }
            }
        } else {
            if let idx = standardModes.firstIndex(where: { $0.width == mode.width && $0.height == mode.height }) {
                if standardModes[idx].id != mode.id {
                    standardModes[idx] = mode
                }
            }
        }

        updateCurrentModeFavoriteFlag()

        if pendingRevertSeconds == nil, let device = effectivePhysicalDevice {
            preferencesStore.addVerifiedModeKey(ModeKey(mode: mode), for: device)
        }
    }
}
