import Foundation
import Testing
@testable import HiDpiSwitcher

// MARK: - Mocks

@MainActor
private final class MockAppUpdateService: AppUpdateManaging {
    var status: UpdateCheckResult = .idle
    var isChecking: Bool = false
    var currentVersion: String = "2.5.1"
    var automaticallyCheckForUpdates: Bool = true
    var recordedAutoCheckValues: [Bool] = []
    var recordedCheckCalls: [Bool] = []
    var nextResult: UpdateCheckResult = .upToDate(version: "2.5.1")

    func setAutoCheckEnabled(_ enabled: Bool) {
        automaticallyCheckForUpdates = enabled
        recordedAutoCheckValues.append(enabled)
    }

    @discardableResult
    func checkForUpdates(isUserInitiated: Bool) async -> UpdateCheckResult {
        recordedCheckCalls.append(isUserInitiated)
        status = nextResult
        return nextResult
    }
}

private final class MockUpdatePreferencesStore: UpdatePreferencesStore, @unchecked Sendable {
    var automaticallyCheckForUpdates: Bool = true

    func setAutomaticallyCheckForUpdates(_ enabled: Bool) {
        automaticallyCheckForUpdates = enabled
    }
}

// MARK: - Test Suite

@Suite("HiDpiSwitcher Sparkle Update Service & Store Tests")
struct UpdateTests {

    @Test("AppUpdateService безопасно инициализируется вне .app бандла")
    @MainActor
    func appUpdateServiceSafeInit() async {
        let service = AppUpdateService()
        #expect(service.isChecking == false)
        #expect(service.status == .idle)

        let result = await service.checkForUpdates(isUserInitiated: false)
        #expect(result == .idle)
    }

    @Test("UpdateStore обновляет хранимое свойство automaticallyCheckForUpdates и синхронизирует сервисы")
    @MainActor
    func updateStoreObservableAutoCheckSync() {
        let mockService = MockAppUpdateService()
        let mockPrefs = MockUpdatePreferencesStore()
        let store = UpdateStore(updateService: mockService, preferencesStore: mockPrefs)

        #expect(store.automaticallyCheckForUpdates == true)
        store.automaticallyCheckForUpdates = false
        #expect(store.automaticallyCheckForUpdates == false)
        #expect(mockPrefs.automaticallyCheckForUpdates == false)
        #expect(mockService.recordedAutoCheckValues == [true, false])
    }

    @Test("UpdateStore синхронизирует настройку автопроверки со Sparkle-сервисом")
    @MainActor
    func updateStoreSyncsAutoCheck() {
        let mockService = MockAppUpdateService()
        let mockPrefs = MockUpdatePreferencesStore()
        mockPrefs.automaticallyCheckForUpdates = false

        let store = UpdateStore(updateService: mockService, preferencesStore: mockPrefs)
        #expect(mockService.recordedAutoCheckValues == [false])
        #expect(store.automaticallyCheckForUpdates == false)

        store.automaticallyCheckForUpdates = true
        #expect(mockPrefs.automaticallyCheckForUpdates == true)
        #expect(mockService.recordedAutoCheckValues == [false, true])
    }

    @Test("UpdateStore проксирует проверку обновлений и отображает доступную версию")
    @MainActor
    func updateStoreCheckAndAvailableVersion() async {
        let mockService = MockAppUpdateService()
        let releaseURL = URL(string: "https://github.com/banzaez/hidpi-switcher/releases/tag/v2.6.0")!
        let downloadURL = URL(string: "https://github.com/banzaez/hidpi-switcher/releases/download/v2.6.0/HiDpiSwitcher-v2.6.0-macOS.zip")!
        mockService.nextResult = .updateAvailable(
            version: "2.6.0",
            releaseNotes: "Поддержка Sparkle",
            releaseURL: releaseURL,
            downloadURL: downloadURL
        )

        let store = UpdateStore(updateService: mockService, preferencesStore: MockUpdatePreferencesStore())
        #expect(store.availableUpdateVersion == nil)

        await store.checkForUpdates(manual: true)
        #expect(mockService.recordedCheckCalls == [true])
        #expect(store.availableUpdateVersion == "2.6.0")
    }
}
