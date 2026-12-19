#if DEBUG
import SwiftUI
import UIKit

/// One in-memory capture per run at a time. Only the lifecycle is published.
/// Samples never invalidate a view or go to the app's diagnostic log. A
/// keyboard trace also keeps its finished copy in the app's own caches, so a
/// Mac that installed this Debug build can copy it off the iPhone.
@MainActor
final class ToasttyPerformanceTrace: NSObject, ObservableObject {
    static let shared = ToasttyPerformanceTrace()
    static var active: ToasttyPerformanceTrace? {
        guard case .recording = shared.state else { return nil }
        return shared
    }

    enum State {
        case idle
        case recording(Recording)
        case finished(Snapshot)
    }

    enum Kind: String, Encodable {
        /// 30 seconds with each display callback, CPU and update timing.
        case performance
        /// 5 minutes without display callbacks or timing marks: focus,
        /// keyboard, chat, scene and window events, each focus loss with its
        /// caller's stack. Long enough to type through a coordinator's reply.
        case keyboard

        var duration: TimeInterval {
            switch self {
            case .performance: 30
            case .keyboard: 300
            }
        }
    }

    enum Event: String, Encodable {
        case frame, scrollGeometry, tracking, interacting, decelerating, animating, idle
        case sessionListChanged, chatAppend, chatRebuild, chatPrepend, chatInitial, chatLiveText, chatMetadata
        case sessionUpdateBegan, sessionUpdateEnded, connectionUpdateBegan, connectionUpdateEnded
        case attentionListBegan, attentionListEnded, chatMetadataRebuilt, chatBody
        case coordinatorOpened, sessionOpened, replyRequested, dismissKeyboard
        case fieldCreated, fieldDismantled, focusBegan, focusEnded, focusRequested
        case resignForFocus, resignForDisabledInput, resignRequested, resignRefused
        case keyboardWillShow, keyboardDidShow, keyboardWillHide, keyboardDidHide
        case inputEnabled, inputDisabled, tabsChanged, selectedConversationChanged
        case sceneWillDeactivate, sceneDidActivate, windowBecameKey, windowResignedKey, screenshot

        /// Marks that only time work. A keyboard trace leaves them out, so
        /// that its longer window stays within the capacity.
        var isTimingMark: Bool {
            switch self {
            case .frame, .sessionUpdateBegan, .sessionUpdateEnded, .connectionUpdateBegan, .connectionUpdateEnded,
                 .attentionListBegan, .attentionListEnded, .chatBody: true
            default: false
            }
        }
    }

    /// One return address of a recorded stack. `atos -l <__TEXT vmaddr>
    /// <vmaddr + offset>` names the function on a Mac that has the image,
    /// such as the device's symbols that Xcode copies for a paired iPhone.
    struct StackFrame: Encodable, Equatable {
        /// The image's file name, such as UIKitCore. Never its path: the
        /// app's path names its install on this device.
        let image: String
        /// From the image's Mach-O header. None when no image holds the
        /// address.
        let offset: UInt?
        /// The nearest symbol that this process can see. System images on
        /// a device often hide theirs.
        let symbol: String?
    }

    struct Entry: Encodable {
        let event: Event
        let elapsedMs: Double
        let mainThreadCPUMs: Double?
        let fieldNumber: Int?
        let frameIntervalMs: Double?
        let targetIntervalMs: Double?
        let offsetY: CGFloat?
        let contentHeight: CGFloat?
        let viewportHeight: CGFloat?
        /// A class name, such as the first responder's or a window's, or
        /// what changed. Never text.
        let detail: String?
        let stack: [StackFrame]?
    }

    enum EndReason: String, Encodable { case manual, timeout, background, capacity }

    struct Snapshot: Encodable {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let kind: Kind
        let reason: EndReason
        let durationMs: Double
        let entries: [Entry]

        /// The times the keyboard went away. UIKit can post its hide
        /// notifications twice for one close, such as at the start and the
        /// end of a drag down the chat: a hide counts only after a show.
        var keyboardCloseCount: Int {
            var count = 0
            var isShown = true
            for entry in entries {
                switch entry.event {
                case .keyboardDidShow: isShown = true
                case .keyboardDidHide where isShown: count += 1; isShown = false
                default: break
                }
            }
            return count
        }
    }

    @MainActor
    final class Recording {
        let started = CACurrentMediaTime()
        let initialCPU = ToasttyPerformanceTrace.cpuMs()
        let kind: Kind
        let duration: TimeInterval
        /// Only a performance trace times each display callback.
        let link: CADisplayLink?
        let timer: Timer
        var previousFrame: CFTimeInterval?
        var entries: [Entry] = []
        private let fields = NSMapTable<UITextView, NSNumber>.weakToStrongObjects()
        private var nextNumber = 1

        init(owner: ToasttyPerformanceTrace, kind: Kind, duration: TimeInterval) {
            self.kind = kind
            self.duration = duration
            link = kind == .performance
                ? CADisplayLink(target: owner, selector: #selector(ToasttyPerformanceTrace.frame(_:))) : nil
            timer = Timer(
                timeInterval: duration, target: owner, selector: #selector(ToasttyPerformanceTrace.timeout(_:)),
                userInfo: nil, repeats: false
            )
            entries.reserveCapacity(8_192)
        }

        func number(for field: UITextView) -> Int {
            if let number = fields.object(forKey: field) { return number.intValue }
            defer { nextNumber += 1 }
            fields.setObject(NSNumber(value: nextNumber), forKey: field)
            return nextNumber
        }
    }

    @Published private(set) var state: State = .idle
    /// The finished keyboard trace's copy in the app's caches, until discard.
    private(set) var savedFile: URL?
    /// Replaces each kind's own duration, for tests.
    private let durationOverride: TimeInterval?
    private let center: NotificationCenter
    private let saveDirectory: URL
    private let capacity = 16_384

    static let defaultSaveDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Traces", isDirectory: true)

    init(duration: TimeInterval? = nil, center: NotificationCenter = .default,
         saveDirectory: URL = ToasttyPerformanceTrace.defaultSaveDirectory) {
        durationOverride = duration
        self.center = center
        self.saveDirectory = saveDirectory
        super.init()
    }

    func start(_ kind: Kind = .performance) {
        guard case .idle = state else { return }
        let capture = Recording(owner: self, kind: kind, duration: durationOverride ?? kind.duration)
        state = .recording(capture)
        for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                     UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
                     UIApplication.didEnterBackgroundNotification, UIApplication.userDidTakeScreenshotNotification,
                     UIScene.willDeactivateNotification, UIScene.didActivateNotification,
                     UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification] {
            center.addObserver(self, selector: #selector(notification(_:)), name: name, object: nil)
        }
        RunLoop.main.add(capture.timer, forMode: .common)
        capture.link?.add(to: .main, forMode: .common)
    }

    func stop(_ reason: EndReason = .manual) {
        guard case .recording(let capture) = state else { return }
        capture.link?.invalidate()
        capture.timer.invalidate()
        center.removeObserver(self)
        let snapshot = Snapshot(
            kind: capture.kind, reason: reason, durationMs: (CACurrentMediaTime() - capture.started) * 1000,
            entries: capture.entries
        )
        // Written at once: a stop at the background may be the app's last
        // chance before iOS suspends it.
        if capture.kind == .keyboard { savedFile = save(snapshot) }
        state = .finished(snapshot)
    }

    func discard() {
        guard case .finished = state else { return }
        if let savedFile { try? FileManager.default.removeItem(at: savedFile) }
        savedFile = nil
        state = .idle
    }

    private func save(_ snapshot: Snapshot) -> URL? {
        let url = saveDirectory.appendingPathComponent(
            "Toastty-\(snapshot.kind.rawValue)-trace-\(Int(Date().timeIntervalSince1970)).json"
        )
        do {
            try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    @objc private func notification(_ note: Notification) {
        let objectClass = note.object.map { String(describing: type(of: $0)) }
        switch note.name {
        case UIResponder.keyboardWillShowNotification: record(.keyboardWillShow)
        case UIResponder.keyboardDidShowNotification: record(.keyboardDidShow)
        // Posted by the code that hides the keyboard: its stack names it.
        // The responder says whether the field still has the focus.
        case UIResponder.keyboardWillHideNotification:
            record(.keyboardWillHide, detail: Self.firstResponderName(), stack: true)
        case UIResponder.keyboardDidHideNotification: record(.keyboardDidHide, detail: Self.firstResponderName())
        case UIApplication.userDidTakeScreenshotNotification: record(.screenshot)
        case UIScene.willDeactivateNotification: record(.sceneWillDeactivate)
        case UIScene.didActivateNotification: record(.sceneDidActivate)
        case UIWindow.didBecomeKeyNotification: record(.windowBecameKey, detail: objectClass)
        case UIWindow.didResignKeyNotification: record(.windowResignedKey, detail: objectClass, stack: true)
        case UIApplication.didEnterBackgroundNotification: stop(.background)
        default: break
        }
    }

    @objc private func timeout(_ timer: Timer) {
        guard case .recording(let capture) = state, timer === capture.timer else { return }
        stop(.timeout)
    }

    @objc private func frame(_ link: CADisplayLink) {
        guard case .recording(let capture) = state, let current = capture.link, link === current else { return }
        record(.frame, frameInterval: capture.previousFrame.map { link.timestamp - $0 },
               targetInterval: link.targetTimestamp - link.timestamp)
        capture.previousFrame = link.timestamp
    }

    /// `stack` records the caller's return addresses: for rare events, such
    /// as a lost focus, whose cause is the code that called.
    func record(
        _ event: Event, field: UITextView? = nil, geometry: ScrollGeometry? = nil,
        frameInterval: TimeInterval? = nil, targetInterval: TimeInterval? = nil,
        detail: String? = nil, stack: Bool = false
    ) {
        guard case .recording(let capture) = state else { return }
        guard capture.kind == .performance || event.isTimingMark == false else { return }
        let elapsed = CACurrentMediaTime() - capture.started
        // A field can report during updateUIView. Never publish a lifecycle
        // change inside that update. The run-loop timer owns expiration.
        guard elapsed < capture.duration, capture.entries.count < capacity else { return }
        let cpu = capture.initialCPU.flatMap { start in Self.cpuMs().map { $0 - start } }
        capture.entries.append(Entry(
            event: event, elapsedMs: elapsed * 1000, mainThreadCPUMs: cpu,
            fieldNumber: field.map(capture.number(for:)),
            frameIntervalMs: frameInterval.map { $0 * 1000 }, targetIntervalMs: targetInterval.map { $0 * 1000 },
            offsetY: geometry?.contentOffset.y.finiteValue, contentHeight: geometry?.contentSize.height.finiteValue,
            viewportHeight: geometry?.containerSize.height.finiteValue,
            detail: detail, stack: stack ? Self.callers() : nil
        ))
        if capture.entries.count == capacity {
            DispatchQueue.main.async { [weak self, weak capture] in
                guard let self, case .recording(let current) = state, current === capture else { return }
                stop(.capacity)
            }
        }
    }

    /// The current return addresses, each as its image and offset. The
    /// first few are the trace's own.
    private static func callers() -> [StackFrame] {
        Thread.callStackReturnAddresses.prefix(72).map { number in
            let address = number.uintValue
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let base = info.dli_fbase else {
                return StackFrame(image: "?", offset: nil, symbol: nil)
            }
            return StackFrame(
                image: info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?",
                offset: address &- UInt(bitPattern: base),
                symbol: info.dli_sname.map { String(cString: $0) }
            )
        }
    }

    /// The class of the responder that has the keyboard focus now, or
    /// "none".
    static func firstResponderName() -> String {
        FirstResponderProbe.found = nil
        defer { FirstResponderProbe.found = nil }
        UIApplication.shared.sendAction(
            #selector(UIResponder.toasttyTraceReportFirstResponder(_:)), to: nil, from: nil, for: nil
        )
        return FirstResponderProbe.found.map { String(describing: type(of: $0)) } ?? "none"
    }

    private static func cpuMs() -> Double? {
        var time = timespec()
        guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0 else { return nil }
        return Double(time.tv_sec) * 1000 + Double(time.tv_nsec) / 1_000_000
    }
}

private extension CGFloat {
    var finiteValue: CGFloat? { isFinite ? self : nil }
}

@MainActor
private enum FirstResponderProbe {
    static weak var found: UIResponder?
}

extension UIResponder {
    /// Sent to the first responder by `firstResponderName()`.
    @objc fileprivate func toasttyTraceReportFirstResponder(_ sender: Any?) {
        FirstResponderProbe.found = self
    }
}

/// Keep the transcript's identity and scroll position when a capture ends.
struct ToasttyPerformanceTraceScroll: ViewModifier {
    @ObservedObject private var trace = ToasttyPerformanceTrace.shared

    func body(content: Content) -> some View {
        let recording = ToasttyPerformanceTrace.active != nil
        content
            .onScrollGeometryChange(for: ScrollGeometry?.self) { recording ? $0 : nil } action: { _, geometry in
                if let geometry { trace.record(.scrollGeometry, geometry: geometry) }
            }
            .onScrollPhaseChange { _, phase, context in
                guard recording else { return }
                let event: ToasttyPerformanceTrace.Event
                switch phase {
                case .tracking: event = .tracking
                case .interacting: event = .interacting
                case .decelerating: event = .decelerating
                case .animating: event = .animating
                case .idle: event = .idle
                @unknown default: return
                }
                trace.record(event, geometry: context.geometry)
            }
    }
}
#endif
