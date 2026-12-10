#if TOASTTY_LINUX_APP_LOGIC
import Foundation

/// Finds the task IDs that a transcript block can name: every UUID in its
/// text, whether in a `toastty://task/<id>` link or in a card's JSON. A UUID
/// that is not a task's costs nothing but a lookup that finds no chip.
enum TranscriptTaskIDs {
    /// The UUIDs in `text`, each once, in the order they first appear.
    static func scan(_ text: String) -> [UUID] {
        var result: [UUID] = []
        var seen: Set<UUID> = []
        var text = text
        text.makeContiguousUTF8()
        _ = text.utf8.withContiguousStorageIfAvailable { bytes in
            scan(bytes, into: &result, seen: &seen)
        }
        return result
    }

    private static let length = 36

    private static func scan(_ bytes: UnsafeBufferPointer<UInt8>, into result: inout [UUID], seen: inout Set<UUID>) {
        guard bytes.count >= length else { return }
        var index = 0
        let last = bytes.count - length
        while index <= last {
            // A UUID starts after a byte that cannot be part of one.
            if index > 0, isHex(bytes[index - 1]) || bytes[index - 1] == UInt8(ascii: "-") {
                index += 1
                continue
            }
            guard matches(bytes, at: index) else {
                index += 1
                continue
            }
            let end = index + length
            if end < bytes.count, isHex(bytes[end]) || bytes[end] == UInt8(ascii: "-") {
                index += 1
                continue
            }
            let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[index..<end]), as: UTF8.self)
            if let id = UUID(uuidString: text), seen.insert(id).inserted {
                result.append(id)
            }
            index = end
        }
    }

    private static func matches(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int) -> Bool {
        for offset in 0..<length {
            let byte = bytes[start + offset]
            switch offset {
            case 8, 13, 18, 23:
                guard byte == UInt8(ascii: "-") else { return false }
            default:
                guard isHex(byte) else { return false }
            }
        }
        return true
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }
}
#endif
