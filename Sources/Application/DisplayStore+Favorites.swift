import Foundation

// MARK: - Избранные пресеты (Favorites)

extension DisplayStore {
    func refreshFavoritesList() {
        guard let device = effectivePhysicalDevice else {
            favoriteModes = []
            isCurrentModeFavorite = false
            return
        }
        let favKeys = preferencesStore.favoriteModeKeys(for: device)
        let resolved = favKeys.compactMap { ModeResolver.findMode(matching: $0, in: availableModes) }
        if favoriteModes != resolved {
            favoriteModes = resolved
        }
        updateCurrentModeFavoriteFlag()
    }

    func updateCurrentModeFavoriteFlag() {
        let isFav: Bool
        if let currentMode {
            let key = ModeKey(mode: currentMode)
            isFav = favoriteModes.contains { ModeKey(mode: $0) == key }
        } else {
            isFav = false
        }
        if isCurrentModeFavorite != isFav {
            isCurrentModeFavorite = isFav
        }
    }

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
}
