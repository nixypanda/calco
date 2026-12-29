/// Where an editor is shown, which decides how the user leaves it.
public enum EditorPresentation: Equatable, Sendable {
    /// Root of a sheet.
    case sheet
    /// Pushed on a stack above its parent.
    case page
    /// In a detail pane, beside the list or day it was opened from.
    case pane

    /// A pushed page goes back; sheets and panes offer Cancel.
    public var usesCancel: Bool {
        self != .page
    }
}
