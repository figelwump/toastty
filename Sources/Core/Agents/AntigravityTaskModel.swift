import Foundation

public enum AntigravityTaskModel {
    public static let name = "gemini-4-neon"
    public static let efforts = ["low", "medium", "high", "xhigh"]
    public static let defaultEffort = "medium"

    public static func variant(model: String?, effort: String?) -> String? {
        var specifiedEffort: String?
        if let model, model != name {
            guard model.hasPrefix(name + "-") else { return nil }
            specifiedEffort = String(model.dropFirst(name.count + 1))
            guard efforts.contains(specifiedEffort ?? "") else { return nil }
        }
        let selected = effort ?? specifiedEffort ?? defaultEffort
        guard efforts.contains(selected) else { return nil }
        return "\(name)-\(selected)"
    }
}
