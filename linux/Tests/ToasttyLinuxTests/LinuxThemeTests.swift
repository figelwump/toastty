import Foundation
import Testing
@testable import ToasttyLinuxUI

@Suite("Linux host CSS")
@MainActor
struct LinuxThemeTests {
    @Test func legacyGTKReceivesSymbolicColorsInsteadOfCustomProperties() {
        let css = LinuxTheme.legacyCSS(LinuxTheme.stylesheet(isDark: true))
        #expect(css.contains("@define-color toastty_working #e8a635;"))
        #expect(css.contains("@define-color toastty_done #7cc47f;"))
        #expect(css.contains("@define-color toastty_done_text #a4dfa6;"))
        #expect(css.contains("border-radius: 12px;"))
        #expect(css.contains("alpha(@toastty_approval, 0.22)"))
        #expect(css.contains("shade(@success_bg_color, 0.65)"))
        #expect(css.contains("var(--") == false)
        #expect(css.contains("color-mix(") == false)
        #expect(css.contains(":root") == false)
    }

    @Test func semanticTextContrastsWithTintedSurfacesInBothModes() throws {
        func luminance(_ color: String) throws -> Double {
            let rgb = try #require(Int(color.dropFirst(), radix: 16))
            func channel(_ shift: Int) -> Double {
                let s = Double((rgb >> shift) & 255) / 255
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }

        // Representative surfaces after blending the card/chip fill over the
        // neutral background, stricter than testing against pure white/black.
        let tintedLight = try luminance("#e4e4e4")
        let tintedDark = try luminance("#3f3f46")
        for tone in LinuxTheme.foregroundPalette {
            let light = try luminance(tone.light)
            let dark = try luminance(tone.dark)
            #expect((tintedLight + 0.05) / (light + 0.05) >= 4.5, "Light \(tone.name)")
            #expect((dark + 0.05) / (tintedDark + 0.05) >= 4.5, "Dark \(tone.name)")
        }
    }

    @Test func legacyGTKResolvesReferencesInOtherStyleProviders() {
        let css = ".panel { color: var(--toastty-terminal-fg); background: color-mix(in srgb, var(--popover-bg-color) 96%, transparent); }"
        #expect(LinuxTheme.legacyCSS(css) == ".panel { color: @toastty_terminal_fg; background: alpha(@popover_bg_color, 0.96); }")
    }
}
