/// Where an editor is shown, which decides how the user leaves it.
public enum EditorPresentation: Equatable, Sendable {
    /// Root of a sheet.
    case sheet
    /// Pushed on a stack above its parent.
    case page
    /// Root of a detail pane, with nothing meaningful behind it.
    case pane

    /// Sheets and panes have no parent to go back to, so they offer Cancel.
    public var usesCancel: Bool {
        self != .page
    }
}
