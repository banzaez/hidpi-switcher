import Foundation

/// Чистый доменный сервис фильтрации, дедупликации, группировки по частотам и подбора видеорежимов.
public enum ModeResolver {
    /// Минимальный размер длинной стороны экрана по умолчанию (поддерживает и альбомную, и портретную ориентацию).
    public static let defaultMinimumLongEdge = 1280

    /// Строит дедуплицированный, сгруппированный по разрешениям и отсортированный каталог режимов.
    public static func buildCatalog(
        rawModes: [DisplayMode],
        currentModeID: Int,
        minimumLongEdge: Int = defaultMinimumLongEdge,
        preferredFrequency: Int? = nil,
        maxLogicalWidth: Int? = nil,
        maxLogicalHeight: Int? = nil
    ) -> ModeCatalog {
        // Отбрасываем «призрачные» частоты, которых нет у нативного сигнала панели:
        // такие режимы система перечисляет, но выводят они обрезанную картинку.
        let (nativeRates, targetAspectRatio) = nativeStats(in: rawModes)

        var uniqueModes: [DisplayMode] = []
        uniqueModes.reserveCapacity(rawModes.count)

        var indexByKey: [ModeKey: Int] = [:]
        indexByKey.reserveCapacity(rawModes.count)

        var current: DisplayMode?

        for entry in rawModes {
            if !nativeRates.isEmpty && entry.id != currentModeID && entry.freq != 0 && !nativeRates.contains(entry.freq) {
                continue
            }
            let key = ModeKey(mode: entry)
            if let existingIndex = indexByKey[key] {
                // Если среди дубликатов попался активный режим системы — сохраняем именно его ID
                if entry.id == currentModeID {
                    uniqueModes[existingIndex] = entry
                }
            } else {
                indexByKey[key] = uniqueModes.count
                uniqueModes.append(entry)
            }

            if entry.id == currentModeID {
                current = entry
            }
        }

        uniqueModes.sort { lhs, rhs in
            if lhs.isHiDPI != rhs.isHiDPI {
                return lhs.isHiDPI && !rhs.isHiDPI
            }
            if lhs.area != rhs.area {
                return lhs.area > rhs.area
            }
            if lhs.freq != rhs.freq {
                return lhs.freq > rhs.freq
            }
            return lhs.width > rhs.width
        }

        // Группируем по (width, height, isHiDPI), чтобы не засорять меню дублями 60/120/144Hz.
        // Для каждого разрешения выбираем:
        // 1) активный режим (если это текущее разрешение),
        // 2) режим с частотой текущего режима (если доступен),
        // 3) режим с максимальной частотой (первый в отсортированном списке).
        // Явно выбранная пользователем частота важнее текущей (иначе она «дрейфует» при смене разрешений)
        let preferredFreq = preferredFrequency ?? current?.freq
        var groupedByResolution: [ResolutionKey: DisplayMode] = [:]
        var orderedResolutionKeys: [ResolutionKey] = []

        for mode in uniqueModes where mode.maxDimension >= minimumLongEdge {
            // При выключенном «Показывать все разрешения» отсекаем:
            // 1) технические 2x backing-буферы виртуального дисплея (например 6880×2880 1x на 3440×1440 экране),
            // 2) искажённые режимы с чужим соотношением сторон (4:3 1600×1200, 1344×1008, 1280×960 на 21:9/16:9 экранах).
            if minimumLongEdge > 0 && mode.id != currentModeID {
                if let maxLogicalWidth, let maxLogicalHeight,
                   mode.width > maxLogicalWidth || mode.height > maxLogicalHeight {
                    continue
                }
                if let targetAspectRatio, mode.height > 0 {
                    let ratio = Double(mode.width) / Double(mode.height)
                    let relativeDiff = abs(ratio - targetAspectRatio) / targetAspectRatio
                    if relativeDiff > 0.08 {
                        continue
                    }
                }
            }

            let resKey = ResolutionKey(mode: mode)
            if let existing = groupedByResolution[resKey] {
                if mode.id == currentModeID {
                    groupedByResolution[resKey] = mode
                } else if existing.id != currentModeID,
                          let preferredFreq,
                          mode.freq == preferredFreq,
                          existing.freq != preferredFreq {
                    groupedByResolution[resKey] = mode
                }
            } else {
                groupedByResolution[resKey] = mode
                orderedResolutionKeys.append(resKey)
            }
        }

        var hidpi: [DisplayMode] = []
        var standard: [DisplayMode] = []
        hidpi.reserveCapacity(orderedResolutionKeys.count)
        standard.reserveCapacity(orderedResolutionKeys.count)

        for key in orderedResolutionKeys {
            guard let representative = groupedByResolution[key] else { continue }
            if representative.isHiDPI {
                hidpi.append(representative)
            } else {
                standard.append(representative)
            }
        }

        // Все доступные частоты обновления для текущего активного разрешения
        let refreshRates: [DisplayMode]
        if let current {
            refreshRates = uniqueModes.filter {
                $0.width == current.width &&
                $0.height == current.height &&
                $0.isHiDPI == current.isHiDPI
            }
        } else {
            refreshRates = []
        }

        return ModeCatalog(
            availableModes: uniqueModes,
            hidpiModes: hidpi,
            standardModes: standard,
            availableRefreshRates: refreshRates,
            currentMode: current
        )
    }

    /// Находит режим с максимальной площадью среди 1x-режимов (или среди всех, если 1x отсутствует).
    private static func maxAreaMode(in modes: [DisplayMode], requiringPositiveHeight: Bool = false) -> (best1x: DisplayMode?, bestAny: DisplayMode?) {
        var best1x: DisplayMode?
        var bestAny: DisplayMode?

        for mode in modes {
            if requiringPositiveHeight && mode.height <= 0 { continue }
            if !mode.isHiDPI, best1x.map({ mode.area > $0.area }) ?? true {
                best1x = mode
            }
            if bestAny.map({ mode.area > $0.area }) ?? true {
                bestAny = mode
            }
        }
        return (best1x, bestAny)
    }

    /// Вычисляет частоты нативного сигнала и нативное соотношение сторон за один проход поиска максимума.
    private static func nativeStats(in modes: [DisplayMode]) -> (refreshRates: Set<Int>, aspectRatio: Double?) {
        let (best1x, bestAny) = maxAreaMode(in: modes)
        let aspectRef: DisplayMode?
        if let best1x, best1x.height > 0 {
            aspectRef = best1x
        } else if let bestAny, bestAny.height > 0 {
            aspectRef = bestAny
        } else {
            aspectRef = modes.first(where: { !$0.isHiDPI && $0.height > 0 })
                ?? modes.first(where: { $0.height > 0 })
        }
        let aspectRatio = aspectRef.map { Double($0.width) / Double($0.height) }

        guard let maxArea = best1x?.area else { return ([], aspectRatio) }
        var rates: Set<Int> = []
        for mode in modes where !mode.isHiDPI && mode.area == maxArea && mode.freq > 0 {
            rates.insert(mode.freq)
        }
        return (rates, aspectRatio)
    }

    /// Нативное соотношение сторон панели (по максимальному по площади режиму).
    public static func nativeAspectRatio(in modes: [DisplayMode]) -> Double? {
        let (standardMax, fallbackMax) = maxAreaMode(in: modes, requiringPositiveHeight: true)
        guard let ref = standardMax ?? fallbackMax else { return nil }
        return Double(ref.width) / Double(ref.height)
    }

    /// Проверяет наличие рабочих промежуточных HiDPI-разрешений (70%–95% от нативного),
    /// которые дают реальный Retina-суперсэмплинг на 2K / Ultrawide мониторах.
    public static func hasIntermediateHiDPIModes(
        in modes: [DisplayMode],
        nativeWidth: Int,
        nativeHeight: Int
    ) -> Bool {
        guard nativeWidth > 0, nativeHeight > 0 else { return false }
        let minW = Int((Double(nativeWidth) * 0.68).rounded())
        let maxW = Int((Double(nativeWidth) * 0.96).rounded())
        let nativeRatio = Double(nativeWidth) / Double(nativeHeight)
        return modes.contains { mode in
            guard mode.isHiDPI, mode.height > 0 else { return false }
            let ratio = Double(mode.width) / Double(mode.height)
            let matchesAspect = abs(ratio - nativeRatio) / nativeRatio <= 0.08
            return matchesAspect && mode.width >= minW && mode.width <= maxW
        }
    }

    /// Частоты нативного сигнала: частоты 1x-режимов с наибольшей площадью (физическое разрешение панели).
    public static func nativeRefreshRates(in modes: [DisplayMode]) -> Set<Int> {
        guard let maxArea = maxAreaMode(in: modes).best1x?.area else { return [] }

        var rates: Set<Int> = []
        for mode in modes where !mode.isHiDPI && mode.area == maxArea && mode.freq > 0 {
            rates.insert(mode.freq)
        }
        return rates
    }

    /// Определяет нативное разрешение и доступные частоты обновления панели для создания виртуального HiDPI-буфера.
    public static func nativePanelSpec(
        in modes: [DisplayMode],
        fallbackMode: DisplayMode? = nil
    ) -> (width: Int, height: Int, primaryFreq: Double, additionalFreqs: [Double]) {
        let (best1x, bestAny) = maxAreaMode(in: modes)

        let reference = best1x ?? fallbackMode ?? bestAny
        let width = reference?.width ?? 2560
        let height = reference?.height ?? 1440

        let sortedRates = nativeRefreshRates(in: modes).sorted(by: >).map(Double.init)
        let rawPrimary = sortedRates.first ?? Double(fallbackMode?.freq ?? reference?.freq ?? 60)
        let primaryFreq = rawPrimary > 0 ? rawPrimary : 60.0
        let additionalFreqs = sortedRates.filter { $0 != primaryFreq }

        return (width, height, primaryFreq, additionalFreqs)
    }

    /// Оставляет только режимы с частотой из нативных таймингов панели (текущий режим сохраняется всегда).
    public static func filterByNativeTimings(
        _ modes: [DisplayMode],
        currentModeID: Int
    ) -> [DisplayMode] {
        let native = nativeRefreshRates(in: modes)
        guard !native.isEmpty else { return modes }
        return modes.filter { $0.id == currentModeID || $0.freq == 0 || native.contains($0.freq) }
    }

    /// Находит конкретный режим в каталоге по сохранённому ключу `ModeKey`.
    public static func findMode(
        matching key: ModeKey,
        in modes: [DisplayMode]
    ) -> DisplayMode? {
        if let exact = modes.first(where: { ModeKey(mode: $0) == key }) {
            return exact
        }
        // Фолбэк: то же разрешение и тип HiDPI с максимальной доступной частотой
        return modes.first(where: {
            $0.width == key.width && $0.height == key.height && $0.isHiDPI == key.isHiDPI
        })
    }

    /// Выбирает следующий избранный режим по кругу (для глобального хоткея переключения пресетов).
    public static func nextFavoriteMode(
        from current: DisplayMode?,
        favorites: [ModeKey],
        in modes: [DisplayMode]
    ) -> DisplayMode? {
        let resolvedFavorites = favorites.compactMap { findMode(matching: $0, in: modes) }
        guard !resolvedFavorites.isEmpty else { return nil }
        guard let current else { return resolvedFavorites.first }

        let currentKey = ModeKey(mode: current)
        if let idx = resolvedFavorites.firstIndex(where: { ModeKey(mode: $0) == currentKey }) {
            let nextIdx = (idx + 1) % resolvedFavorites.count
            return resolvedFavorites[nextIdx]
        }
        return resolvedFavorites.first
    }

    /// Подбирает оптимальный режим при переключении тумблера HiDPI (1x <-> 2x).
    public static func findToggleTarget(
        from current: DisplayMode,
        in modes: [DisplayMode]
    ) -> DisplayMode? {
        let targetHiDPI = !current.isHiDPI
        let candidates = modes.filter { $0.isHiDPI == targetHiDPI }
        guard !candidates.isEmpty else { return nil }

        // 1. Точное совпадение логической геометрии и частоты обновления
        if let exact = candidates.first(where: {
            $0.width == current.width && $0.height == current.height && $0.freq == current.freq
        }) {
            return exact
        }

        // 2. Та же логическая геометрия (выбираем ближайшую частоту, при равенстве — более высокую)
        let sameGeometry = candidates.filter {
            $0.width == current.width && $0.height == current.height
        }
        if let bestGeometryMatch = sameGeometry.min(by: {
            isBetterFrequencyMatch($0, $1, targetFreq: current.freq)
        }) {
            return bestGeometryMatch
        }

        // 3. Парный физический Retina-режим (например, 3840×2160 1x -> 1920×1080 2x или наоборот)
        let scaledWidth = targetHiDPI ? current.width / 2 : current.width * 2
        let scaledHeight = targetHiDPI ? current.height / 2 : current.height * 2
        let scaledMatches = candidates.filter {
            $0.width == scaledWidth && $0.height == scaledHeight
        }
        if let bestScaled = scaledMatches.min(by: {
            isBetterFrequencyMatch($0, $1, targetFreq: current.freq)
        }) {
            return bestScaled
        }

        // 4. То же соотношение сторон и ближайшая площадь с сохранением частоты
        let sameAspect = candidates.filter { $0.aspectRatioBucket == current.aspectRatioBucket }
        let pool = sameAspect.isEmpty ? candidates : sameAspect

        return pool.min { lhs, rhs in
            let areaDiff0 = abs(lhs.area - current.area)
            let areaDiff1 = abs(rhs.area - current.area)
            if areaDiff0 != areaDiff1 {
                return areaDiff0 < areaDiff1
            }
            return isBetterFrequencyMatch(lhs, rhs, targetFreq: current.freq)
        }
    }

    private static func isBetterFrequencyMatch(
        _ lhs: DisplayMode,
        _ rhs: DisplayMode,
        targetFreq: Int
    ) -> Bool {
        let d0 = abs(lhs.freq - targetFreq)
        let d1 = abs(rhs.freq - targetFreq)
        return d0 != d1 ? d0 < d1 : lhs.freq > rhs.freq
    }
}
