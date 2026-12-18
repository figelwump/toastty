#if DEBUG
import SwiftUI
import UIKit

/// One in-memory capture per run at a time. Only the lifecycle is published.
/// Samples never invalidate a view or go to the app's diagnostic log.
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

    enum Event: String, Encodable {
        case frame, scrollGeometry, tracking, interacting, decelerating, animating, idle
        case sessionListChanged, chatAppend, chatRebuild, chatPrepend, chatInitial, chatLiveText, chatMetadata
        case sessionUpdateBegan, sessionUpdateEnded, connectionUpdateBegan, connectionUpdateEnded
        case attentionListBegan, attentionListEnded, chatMetadataRebuilt, chatBody
        case coordinatorOpened, sessionOpened, replyRequested, dismissKeyboard
        case fieldCreated, fieldDismantled, focusBegan, focusEnded, focusRequested
        case resignForFocus, resignForDisabledInput, resignRequested, resignRefused
        case keyboardWillShow, keyboardDidShow, keyboardWillHide, keyboardDidHide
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
    }

    enum EndReason: String, Encodable { case manual, timeout, background, capacity }

    struct Snapshot: Encodable {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let reason: EndReason
        let durationMs: Double
        let entries: [Entry]
    }

    @MainActor
    final class Recording {
        let started = CACurrentMediaTime()
        let initialCPU = ToasttyPerformanceTrace.cpuMs()
        let link: CADisplayLink
        let timer: Timer
        var previousFrame: CFTimeInterval?
        var entries: [Entry] = []
        private let fields = NSMapTable<UITextView, NSNumber>.weakToStrongObjects()
        private var nextNumber = 1

        init(owner: ToasttyPerformanceTrace, duration: TimeInterval) {
            link = CADisplayLink(target: owner, selector: #selector(ToasttyPerformanceTrace.frame(_:)))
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
    private let duration: TimeInterval
    private let center: NotificationCenter
    private let capacity = 16_384

    init(duration: TimeInterval = 30, center: NotificationCenter = .default) {
        self.duration = duration
        self.center = center
        super.init()
    }

    func start() {
        guard case .idle = state else { return }
        let capture = Recording(owner: self, duration: duration)
        state = .recording(capture)
        for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                     UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
                     UIApplication.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(notification(_:)), name: name, object: nil)
        }
        RunLoop.main.add(capture.timer, forMode: .common)
        capture.link.add(to: .main, forMode: .common)
    }

    func stop(_ reason: EndReason = .manual) {
        guard case .recording(let capture) = state else { return }
        capture.link.invalidate()
        capture.timer.invalidate()
        center.removeObserver(self)
        state = .finished(Snapshot(
            reason: reason, durationMs: (CACurrentMediaTime() - capture.started) * 1000, entries: capture.entries
        ))
    }

    func discard() {
        guard case .finished = state else { return }
        state = .idle
    }

    @objc private func notification(_ note: Notification) {
        switch note.name {
        case UIResponder.keyboardWillShowNotification: record(.keyboardWillShow)
        case UIResponder.keyboardDidShowNotification: record(.keyboardDidShow)
        case UIResponder.keyboardWillHideNotification: record(.keyboardWillHide)
        case UIResponder.keyboardDidHideNotification: record(.keyboardDidHide)
        case UIApplication.didEnterBackgroundNotification: stop(.background)
        default: break
        }
    }

    @objc private func timeout(_ timer: Timer) {
        guard case .recording(let capture) = state, timer === capture.timer else { return }
        stop(.timeout)
    }

    @objc private func frame(_ link: CADisplayLink) {
        guard case .recording(let capture) = state, link === capture.link else { return }
        record(.frame, frameInterval: capture.previousFrame.map { link.timestamp - $0 },
               targetInterval: link.targetTimestamp - link.timestamp)
        capture.previousFrame = link.timestamp
    }

    func record(
        _ event: Event, field: UITextView? = nil, geometry: ScrollGeometry? = nil,
        frameInterval: TimeInterval? = nil, targetInterval: TimeInterval? = nil
    ) {
        guard case .recording(let capture) = state else { return }
        let elapsed = CACurrentMediaTime() - capture.started
        // A field can report during updateUIView. Never publish a lifecycle
        // change inside that update. The run-loop timer owns expiration.
        guard elapsed < duration, capture.entries.count < capacity else { return }
        let cpu = capture.initialCPU.flatMap { start in Self.cpuMs().map { $0 - start } }
        capture.entries.append(Entry(
            event: event, elapsedMs: elapsed * 1000, mainThreadCPUMs: cpu,
            fieldNumber: field.map(capture.number(for:)),
            frameIntervalMs: frameInterval.map { $0 * 1000 }, targetIntervalMs: targetInterval.map { $0 * 1000 },
            offsetY: geometry?.contentOffset.y.finiteValue, contentHeight: geometry?.contentSize.height.finiteValue,
            viewportHeight: geometry?.containerSize.height.finiteValue
        ))
        if capture.entries.count == capacity {
            DispatchQueue.main.async { [weak self, weak capture] in
                guard let self, case .recording(let current) = state, current === capture else { return }
                stop(.capacity)
            }
        }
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
