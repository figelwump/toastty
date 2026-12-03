import CGtk
import Testing
@testable import ToasttyLinuxUI

@MainActor
struct CoordinatorPushToTalkTests {
    private let f8 = CoordinatorPushToTalk.key
    private let unmodified = GdkModifierType(rawValue: 0)

    @Test func repeatAndUnrelatedKeysDoNotChangeTheHold() {
        var presses = 0
        var releases = 0
        let shortcut = CoordinatorPushToTalk {
            presses += 1
            return .handled { releases += 1 }
        }
        #expect(shortcut.keyPressed(f8, keycode: 74, modifiers: unmodified))
        #expect(shortcut.keyPressed(f8, keycode: 74, modifiers: GDK_SHIFT_MASK))
        #expect(!shortcut.keyPressed(UInt32(GDK_KEY_A), keycode: 38, modifiers: GDK_SHIFT_MASK))
        #expect(!shortcut.keyReleased(UInt32(GDK_KEY_A), keycode: 38))
        #expect(presses == 1)
        #expect(releases == 0)
        #expect(shortcut.keyReleased(0, keycode: 74))
        #expect(!shortcut.keyReleased(f8, keycode: 74))
        #expect(releases == 1)
    }

    @Test func onlyUnmodifiedF8InTheComposerCanStartAndReleaseDoesNotNeedFocus() {
        var composerHasFocus = false
        var releases = 0
        let shortcut = CoordinatorPushToTalk {
            composerHasFocus ? .handled { releases += 1 } : .ignored
        }
        #expect(!shortcut.keyPressed(f8, keycode: 74, modifiers: unmodified))
        composerHasFocus = true
        #expect(!shortcut.keyPressed(f8, keycode: 74, modifiers: unmodified))
        #expect(!shortcut.keyReleased(f8, keycode: 74))
        #expect(!shortcut.keyPressed(f8, keycode: 74, modifiers: GDK_CONTROL_MASK))
        #expect(!shortcut.keyPressed(f8, keycode: 74, modifiers: unmodified))
        #expect(!shortcut.keyReleased(f8, keycode: 74))
        #expect(shortcut.keyPressed(f8, keycode: 74, modifiers: GDK_LOCK_MASK))
        composerHasFocus = false
        #expect(shortcut.keyReleased(f8, keycode: 74))
        #expect(releases == 1)
        #expect(ShortcutMatcher(bindings: LinuxCommandTable.all).match(keyval: f8, unshiftedKeyval: nil, state: 0, consumed: 0) == nil)
    }

    @Test func losingTheWindowEndsTheHoldOnceAndAllowsAnotherPress() {
        var releases = 0
        let shortcut = CoordinatorPushToTalk { .handled { releases += 1 } }
        #expect(shortcut.keyPressed(f8, keycode: 74, modifiers: unmodified))
        shortcut.endHold()
        shortcut.endHold()
        #expect(!shortcut.keyReleased(f8, keycode: 74))
        #expect(releases == 1)
        #expect(shortcut.keyPressed(f8, keycode: 74, modifiers: unmodified))
        #expect(shortcut.keyReleased(f8, keycode: 74))
        #expect(releases == 2)
    }

    @Test func setupOrBusyPressStillSuppressesRepeatUntilRelease() {
        var presses = 0
        let shortcut = CoordinatorPushToTalk {
            presses += 1
            return .handled(release: nil)
        }
        #expect(shortcut.keyPressed(f8, keycode: 0, modifiers: unmodified))
        #expect(shortcut.keyPressed(f8, keycode: 0, modifiers: unmodified))
        #expect(!shortcut.keyReleased(UInt32(GDK_KEY_A), keycode: 0))
        #expect(shortcut.keyReleased(f8, keycode: 0))
        #expect(presses == 1)
    }
}
