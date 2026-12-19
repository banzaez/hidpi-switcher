import AppKit
import SwiftUI

/// Содержимое меню в строке состояния (Menu Bar).
struct MenuBarContentView: View {
    @Bindable var displayStore: DisplayStore
    let launchStore: LaunchAtLoginStore
    @Bindable var updateStore: UpdateStore

    private var displaySelectionBinding: Binding<CGDirectDisplayID> {
        Binding(
            get: { displayStore.selectedDisplayID },
            set: { displayStore.selectDisplay($0) }
        )
    }

    var body: some View {
        // 0. Баннер доступного обновления (если найдено)
        if let availableVersion = updateStore.availableUpdateVersion {
            Button(L("Update available (%@)...", availableVersion)) {
                Task {
                    await updateStore.checkForUpdates(manual: true)
                }
            }
            Divider()
        }

        // 1. Выбор монитора (если подключено более одного)
        if displayStore.connectedDisplays.count > 1 {
            Menu(L("Display: %@", displayStore.selectedDevice?.cleanName ?? L("Display"))) {
                Picker(L("Display"), selection: displaySelectionBinding) {
                    ForEach(displayStore.connectedDisplays) { device in
                        Text(device.menuTitle)
                            .tag(device.id)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Divider()
        }

        // 2. Текущее состояние выбранного монитора
        if let current = displayStore.currentMode {
            VStack(alignment: .leading, spacing: 2) {
                if let curDevice = displayStore.effectivePhysicalDevice ?? displayStore.selectedDevice {
                    Text(displayStore.isVirtualHiDPIActive ? L("%@ • Virtual HiDPI", curDevice.cleanName) : curDevice.cleanName)
                        .font(.headline)
                }
                Text(L("Resolution: %d × %d", current.width, current.height))
                    .font(.subheadline)
                Text(current.statusSubtitle)
                    .font(.caption)
                    .foregroundStyle(current.isHiDPI ? .green : .secondary)
            }
        } else {
            Text(L("Detecting display..."))
        }

        if let statusMessage = displayStore.statusMessage {
            Text(statusMessage)
                .font(.caption)
                .foregroundStyle(.green)
        }

        if displayStore.needsVirtualHiDPIHint {
            Text("ℹ️ \(L("No working HiDPI modes — enable \"Virtual HiDPI Buffer\" below"))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        // 4. Вывод ошибок каждого слоя отдельно
        if let displayError = displayStore.lastError {
            Text("⚠️ \(displayError)")
                .font(.caption)
                .foregroundStyle(.red)
        }
        if let launchError = launchStore.lastError {
            Text("⚠️ \(launchError)")
                .font(.caption)
                .foregroundStyle(.red)
            if launchStore.requiresApproval {
                Button(L("Open Login Items Settings...")) {
                    launchStore.openSystemSettingsLoginItems()
                }
            }
        }

        Divider()

        // 5. Главный тумблер HiDPI для выбранного монитора
        Toggle(L("HiDPI Mode (Retina)  ⌃⌥⌘H"), isOn: Binding(
            get: { displayStore.isHiDPIActive },
            set: { _ in displayStore.toggleHiDPI() }
        ))
        .disabled(displayStore.currentMode == nil)

        // 6. Отдельный переключатель частоты обновления (Hz) для текущего разрешения
        if displayStore.availableRefreshRates.count > 1,
           let current = displayStore.currentMode {
            ModeMenu(
                title: L("Refresh Rate: %@", current.refreshRateTitle),
                modes: displayStore.availableRefreshRates,
                currentID: current.id,
                labelProvider: \.refreshRateTitle
            ) { mode in
                displayStore.setRefreshRate(mode.freq)
            }
        }

        Divider()

        // 7. Избранные пресеты (быстрое переключение в 1 клик или по ⌃⌥⌘F)
        if !displayStore.favoriteModes.isEmpty {
            ForEach(displayStore.favoriteModes) { fav in
                Button {
                    displayStore.selectFavorite(fav)
                } label: {
                    Text(fav.id == displayStore.currentMode?.id ? "✓ \(fav.favoriteTitle)" : fav.favoriteTitle)
                }
            }
        }

        if displayStore.currentMode != nil {
            Button(displayStore.isCurrentModeFavorite
                   ? "☆ \(L("Remove current mode from Favorites"))"
                   : "★ \(L("Add current mode to Favorites"))") {
                displayStore.toggleCurrentModeFavorite()
            }
        }

        Divider()

        // 8. Сгруппированные по геометрии списки разрешений (без дублей герцовки)
        ModeMenu(
            title: L("All HiDPI Resolutions (2x)"),
            modes: displayStore.hidpiModes,
            currentID: displayStore.currentMode?.id,
            onSelect: displayStore.setMode
        )

        ModeMenu(
            title: L("All Low-Res Resolutions (1x)"),
            modes: displayStore.standardModes,
            currentID: displayStore.currentMode?.id,
            onSelect: displayStore.setMode
        )

        // 9. Разблокировка 2K / QHD (2560×1440) и Ultrawide (3440×1440) на Apple Silicon
        if displayStore.isBuiltinSelected {
            Text("ℹ️ \(L("Built-in MacBook display already runs in native Retina HiDPI"))")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Button(displayStore.isVirtualHiDPIActive
                   ? "✓ \(L("Virtual HiDPI Buffer (2K / Ultrawide)"))"
                   : L("Virtual HiDPI Buffer (2K / Ultrawide)")) {
                // Выполняем асинхронно после закрытия меню macOS, чтобы WindowServer
                // вышел из модального Menu Tracking Loop и не отклонял реконфигурацию экранов
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    displayStore.toggleVirtualHiDPI()
                }
            }
            .disabled(!displayStore.canManageVirtualHiDPI)

            Menu(L("System Override Profile")) {
                Button(displayStore.hasInstalledSystemOverride
                       ? L("Remove System Override Profile...")
                       : L("Install System Override Profile...")) {
                    Task {
                        await displayStore.toggleSystemOverride()
                    }
                }
                .disabled(displayStore.isInstallingOverride || !displayStore.canManageSystemOverride)
            }
        }

        Divider()

        // 10. Настройки поведения и автозапуска
        Menu(L("Settings")) {
            Toggle(L("Launch at Login"), isOn: Binding(
                get: { launchStore.isEnabled },
                set: { launchStore.setEnabled($0) }
            ))

            Toggle(L("Restore Mode on Connect"), isOn: $displayStore.autoRestoreSavedMode)

            Toggle(L("Global Shortcuts (⌃⌥⌘H / ⌃⌥⌘F)"), isOn: $displayStore.globalHotKeysEnabled)

            Toggle(L("Show Resolutions < 1280px"), isOn: $displayStore.showAllResolutions)

            Toggle(L("Always Confirm Mode Changes"), isOn: $displayStore.alwaysConfirmModeChanges)

            Divider()

            Toggle(L("Automatically Check for Updates"), isOn: Binding(
                get: { updateStore.automaticallyCheckForUpdates },
                set: { updateStore.automaticallyCheckForUpdates = $0 }
            ))

            Button(updateStore.isChecking ? L("Checking for Updates...") : L("Check for Updates...")) {
                Task {
                    await updateStore.checkForUpdates(manual: true)
                }
            }
            .disabled(updateStore.isChecking)

            Divider()

            Text("HiDpiSwitcher v\(updateStore.currentVersion)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Divider()

        Button(L("Refresh Displays")) {
            displayStore.refreshDisplays()
            launchStore.refresh()
        }
        .keyboardShortcut("r", modifiers: .command)

        Button(L("Quit")) {
            displayStore.cleanupOnTerminate()
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }
}

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var displayStore: DisplayStore?

    func applicationWillTerminate(_ notification: Notification) {
        displayStore?.cleanupOnTerminate()
    }
}

@main
struct HiDpiApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @State private var displayStore: DisplayStore
    @State private var launchStore = LaunchAtLoginStore()
    @State private var updateStore: UpdateStore
    private let revertPresenter: RevertConfirmationPresenter

    init() {
        let rPresenter = RevertConfirmationPresenter()
        self.revertPresenter = rPresenter
        let dStore = DisplayStore(revertPresenter: rPresenter)
        _displayStore = State(initialValue: dStore)

        let uStore = UpdateStore()
        _updateStore = State(initialValue: uStore)
    }

    private var menuBarIconState: MenuBarIconState {
        if displayStore.pendingRevertSeconds != nil {
            return .pendingRevert
        }
        if displayStore.isVirtualHiDPIActive {
            return .virtualHiDPI
        }
        return displayStore.isHiDPIActive ? .hidpi : .standard
    }

    private var menuBarAccessibilityLabel: String {
        switch menuBarIconState {
        case .hidpi:
            return L("HiDpiSwitcher: HiDPI active")
        case .virtualHiDPI:
            return L("HiDpiSwitcher: Virtual HiDPI active")
        case .standard:
            return L("HiDpiSwitcher: Standard 1x mode")
        case .pendingRevert:
            return L("HiDpiSwitcher: Confirm display mode")
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(
                displayStore: displayStore,
                launchStore: launchStore,
                updateStore: updateStore
            )
            .onAppear {
                appDelegate.displayStore = displayStore
            }
        } label: {
            Image(nsImage: MenuBarIcon.image(for: menuBarIconState))
                .accessibilityLabel(menuBarAccessibilityLabel)
                .onAppear {
                    appDelegate.displayStore = displayStore
                }
        }
    }
}
