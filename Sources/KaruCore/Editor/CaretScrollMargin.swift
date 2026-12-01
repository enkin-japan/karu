import Foundation

/// Caret scroll margin (G3, decision U2): keyboard edits and programmatic jumps
/// keep a third of the viewport below the caret and two lines above it, and the
/// document gets a third of the viewport of blank space after its last line so
/// the last line can sit at two thirds of the window. Mouse clicks and drags
/// are left alone.
///
/// Pure geometry only; `EditorTextView` queries the rect of the target range
/// (never the whole document) and applies the result. Nothing is stored.
public enum CaretScrollMargin {
    /// UserDefaults key backing the on/off toggle. Defaults to **on** when unset.
    public static let enabledKey = "editor.caretScrollMargin"

    /// Whether the margin is enabled (reads UserDefaults, `true` when unset).
    /// Mirrors `AutoClosePairs.defaultEnabled`.
    public static var defaultEnabled: Bool {
        if UserDefaults.standard.object(forKey: enabledKey) != nil {
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        return true
    }

    /// Below this many line heights the viewport counts as small: one line of
    /// margin above and below instead of two lines / a third of the viewport.
    static let smallViewportLines: CGFloat = 6

    /// Lines kept above the caret in a normal-sized viewport.
    static let linesAbove: CGFloat = 2

    /// Space to keep visible above and below the target range.
    static func margins(visibleHeight: CGFloat, lineHeight: CGFloat) -> (above: CGFloat, below: CGFloat) {
        guard visibleHeight > 0, lineHeight > 0 else { return (0, 0) }
        if visibleHeight < smallViewportLines * lineHeight {
            return (lineHeight, lineHeight)
        }
        return (linesAbove * lineHeight, visibleHeight / 3)
    }

    /// Blank space added after the last line: a third of the viewport, rounded
    /// down to an even number of points so it splits into whole halves (the
    /// text container inset is symmetric; see `EditorTextView`).
    static func bottomOverscroll(visibleHeight: CGFloat) -> CGFloat {
        guard visibleHeight > 0 else { return 0 }
        return ((visibleHeight / 3) / 2).rounded(.down) * 2
    }

    /// The rect to scroll visible for a target range occupying `target`
    /// (view coordinates), or `nil` when the plain AppKit behaviour applies:
    /// the range plus its margins does not fit the viewport (a large
    /// selection, a tiny window). The horizontal extent is `visible`'s own, so
    /// the extra scroll is purely vertical.
    static func scrollRect(target: CGRect, visible: CGRect, lineHeight: CGFloat) -> CGRect? {
        let margin = margins(visibleHeight: visible.height, lineHeight: lineHeight)
        let height = target.height + margin.above + margin.below
        guard margin.below > 0, height <= visible.height else { return nil }
        return CGRect(x: visible.minX, y: target.minY - margin.above, width: visible.width, height: height)
    }
}
