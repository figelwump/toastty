import CGtk
import Testing
@testable import ToasttyLinuxUI

@MainActor
struct CoordinatorPushToTalkTests {
    private let s = CoordinatorPushToTalk.key
    private let capitalS = UInt32(GDK_KEY_S)
    private let chord = GdkModifierType(rawValue: CoordinatorPushToTalk.modifiers)
    private let unmodified = GdkModifierType(rawValue: 0)

    @Test func repeatAndUnrelatedKeysDoNotChangeTheHold() {
        var presses = 0
        var releases = 0
        let shortcut = CoordinatorPushToTalk {
            presses += 1
            return .handled { releases += 1 }
        }
        #expect(shortcut.keyPressed(capitalS, keycode: 39, modifiers: chord))
        #expect(shortcut.keyPressed(capitalS, keycode: 39, modifiers: GDK_SHIFT_MASK))
        #expect(!shortcut.keyPressed(UInt32(GDK_KEY_A), keycode: 38, modifiers: GDK_SHIFT_MASK))
        #expect(!shortcut.keyReleased(UInt32(GDK_KEY_A), keycode: 38))
        #expect(presses == 1)
        #expect(releases == 0)
        #expect(shortcut.keyReleased(s, keycode: 39))
        #expect(!shortcut.keyReleased(s, keycode: 39))
        #expect(releases == 1)
    }

    @Test func onlyExactChordCanStartAndPlainSStillTypes() {
        var presses = 0
        let shortcut = CoordinatorPushToTalk {
            presses += 1
            return .handled(release: nil)
        }
        #expect(!shortcut.keyPressed(s, keycode: 39, modifiers: unmodified))
        #expect(!shortcut.keyPressed(capitalS, keycode: 39, modifiers: chord))
        #expect(!shortcut.keyReleased(s, keycode: 39))
        #expect(!shortcut.keyPressed(s, keycode: 39, modifiers: GDK_CONTROL_MASK))
        #expect(!shortcut.keyReleased(s, keycode: 39))
        let extra = GdkModifierType(rawValue: chord.rawValue | GDK_ALT_MASK.rawValue)
        #expect(!shortcut.keyPressed(capitalS, keycode: 39, modifiers: extra))
        #expect(!shortcut.keyReleased(s, keycode: 39))
        let capsLock = GdkModifierType(rawValue: chord.rawValue | GDK_LOCK_MASK.rawValue)
        #expect(shortcut.keyPressed(s, keycode: 39, modifiers: capsLock))
        #expect(shortcut.keyReleased(capitalS, keycode: 39))
        #expect(presses == 1)
        #expect(ShortcutMatcher(bindings: LinuxCommandTable.all).match(
            keyval: capitalS, unshiftedKeyval: s, state: chord.rawValue, consumed: 0
        ) == nil)
    }

    @Test func releasingAModifierEndsTheHoldButKeepsSwallowingSUntilKeyUp() {
        var presses = 0
        var releases = 0
        let shortcut = CoordinatorPushToTalk {
            presses += 1
            return .handled { releases += 1 }
        }
        #expect(shortcut.keyPressed(capitalS, keycode: 39, modifiers: chord))
        #expect(!shortcut.keyReleased(UInt32(GDK_KEY_Shift_L), keycode: 50))
        #expect(releases == 1)
        #expect(shortcut.keyPressed(capitalS, keycode: 39, modifiers: chord))
        #expect(shortcut.keyReleased(s, keycode: 39))
        #expect(presses == 1)
        #expect(releases == 1)
    }

    @Test func losingTheWindowEndsTheHoldOnceAndAllowsAnotherPress() {
        var releases = 0
        let shortcut = CoordinatorPushToTalk { .handled { releases += 1 } }
        #expect(shortcut.keyPressed(capitalS, keycode: 39, modifiers: chord))
        shortcut.endHold()
        shortcut.endHold()
        #expect(!shortcut.keyReleased(s, keycode: 39))
        #expect(releases == 1)
        #expect(shortcut.keyPressed(capitalS, keycode: 39, modifiers: chord))
        #expect(shortcut.keyReleased(s, keycode: 39))
        #expect(releases == 2)
    }

    @Test func setupWaitsForTheLetterReleaseAndDoesNotRequireAHardwareCode() {
        var setups = 0
        let shortcut = CoordinatorPushToTalk { .onKeyUp { setups += 1 } }
        #expect(shortcut.keyPressed(capitalS, keycode: 0, modifiers: chord))
        #expect(!shortcut.keyReleased(UInt32(GDK_KEY_Shift_L), keycode: 0))
        #expect(shortcut.keyPressed(s, keycode: 0, modifiers: unmodified))
        #expect(setups == 0)
        #expect(shortcut.keyReleased(s, keycode: 0))
        #expect(setups == 1)
        #expect(shortcut.keyPressed(capitalS, keycode: 0, modifiers: chord))
        shortcut.endHold()
        #expect(setups == 1)
    }

    @Test func theRecordingToastShowsTheEndOfTheLiveWords() {
        #expect(CoordinatorWindowUI.recordingToastTitle(" \n") == "Recording for Coordinator…")
        #expect(CoordinatorWindowUI.recordingToastTitle(" Check the build.") == "Recording: Check the build.")
        let long = "Please check the build on toastty mini, then open a pull request against the Linux tasks branch."
        let title = CoordinatorWindowUI.recordingToastTitle(long)
        #expect(title == "Recording: …then open a pull request against the Linux tasks branch.")
        #expect(CoordinatorWindowUI.recordingToastTitle(String(repeating: "a", count: 70))
            == "Recording: …" + String(repeating: "a", count: 60))
    }
}
