import Foundation

public protocol UpdatePreferencesStore: Sendable {
    var automaticallyCheckForUpdates: Bool { get }
    func setAutomaticallyCheckForUpdates(_ enabled: Bool)
}

public final class UserDefaultsUpdatePreferencesStore: UpdatePreferencesStore, Sendable {
    private nonisolated(unsafe) let defaults: UserDefaults

    private enum Keys {
        static let autoCheck = "UpdateStore.automaticallyCheckForUpdates"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.autoCheck: true
        ])
    }

    public var automaticallyCheckForUpdates: Bool {
        defaults.bool(forKey: Keys.autoCheck)
    }

    public func setAutomaticallyCheckForUpdates(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.autoCheck)
    }
}
