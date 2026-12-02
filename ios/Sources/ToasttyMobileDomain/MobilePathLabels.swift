import Foundation

/// How the phone shortens a path, as the Mac does
/// (`SidebarSessionPresentation.frontTrimmedPathLabels`).
public enum MobilePathLabels {
    /// A path's display forms, longest first: the whole path, then ".../"
    /// and fewer of its last folders, down to the last one. A view shows the
    /// first that fits, so a cut path keeps its end, the part that tells
    /// worktrees apart, and never cuts inside a folder name.
    public static func frontTrimmed(_ path: String) -> [String] {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard components.count > 1 else { return [path] }
        return [path] + (1..<components.count).map { dropped in
            ".../" + components.dropFirst(dropped).joined(separator: "/")
        }
    }
}
