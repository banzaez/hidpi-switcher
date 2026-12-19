import Foundation
import Testing
@testable import HiDpiSwitcher

@Suite("HiDpiSwitcher Formatters & Override Installer Tests")
struct FormattersAndOverrideTests {

    @Test("DisplayFormatters корректно форматируют HiDPI и стандартные режимы")
    func displayModeFormatting() {
        let hidpi = DisplayMode(id: 1, width: 2560, height: 1440, freq: 120, density: 2.0, isHiDPI: true)
        #expect(hidpi.menuTitle == "2560 × 1440 [Retina 2x] @ 120Hz")
        #expect(hidpi.refreshRateTitle == "120 Hz")
        #expect(hidpi.favoriteTitle == "★ 2560 × 1440 [2x] @ 120Hz")
        #expect(hidpi.statusSubtitle.contains("Retina 2x HiDPI"))
        #expect(hidpi.statusSubtitle.contains("120Hz"))

        let standard = DisplayMode(id: 2, width: 1920, height: 1080, freq: 0, density: 1.0, isHiDPI: false)
        #expect(standard.menuTitle == "1920 × 1080 [1x]")
        #expect(standard.refreshRateTitle == "Default")
        #expect(standard.favoriteTitle == "★ 1920 × 1080 [1x]")
        #expect(standard.statusSubtitle.contains("Standard 1x"))
    }

    @Test("DisplayDevice.menuTitle очищает суффикс (HiDPI) и помечает встроенный экран")
    func displayDeviceMenuTitle() {
        let external = DisplayDevice(id: 1, name: "LG UltraWide (HiDPI)", isMain: false, isBuiltin: false)
        #expect(external.menuTitle == "LG UltraWide")

        let builtin = DisplayDevice(id: 2, name: "Color LCD", isMain: true, isBuiltin: true)
        #expect(builtin.menuTitle == "Color LCD (Built-in)")
    }

    @Test("SystemDisplayOverrideInstaller определяет наличие файла Override во временной директории")
    @MainActor
    func overrideInstallerDetection() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("hidpi-override-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let device = DisplayDevice(
            id: 10,
            name: "Test Monitor",
            isMain: false,
            isBuiltin: false,
            vendorNumber: 0x1E6D,
            modelNumber: 0x5B11
        )
        let installer = SystemDisplayOverrideInstaller(baseDirectory: tempBase.path)
        #expect(installer.isOverrideInstalled(for: device) == false)

        let overridePath = CustomHiDPISpec.overrideFilePath(
            vendorID: device.vendorNumber,
            productID: device.modelNumber,
            baseDirectory: tempBase.path
        )
        let overrideURL = URL(fileURLWithPath: overridePath)
        try FileManager.default.createDirectory(
            at: overrideURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let resolutions = CustomHiDPISpec.recommendedResolutions(nativeWidth: 2560, nativeHeight: 1440)
        let dict = CustomHiDPISpec.buildOverridePlistDictionary(device: device, resolutions: resolutions)
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: overrideURL, options: .atomic)

        #expect(installer.isOverrideInstalled(for: device) == true)
    }
}
