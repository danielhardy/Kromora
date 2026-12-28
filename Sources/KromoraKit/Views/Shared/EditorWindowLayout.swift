import Foundation

/// Arrangement based on the available window, independent of device and size class.
struct EditorWindowLayout: Equatable {
    enum Arrangement: Equatable {
        case stacked
        case sideBySideShort
        case sideBySide
    }

    let arrangement: Arrangement
    /// The most the controls under a stacked photo may take. A tall window has room to spare, and
    /// the lists among those controls need it to show more than a single row.
    let stackedControlsHeightLimit: CGFloat

    init(size: CGSize) {
        stackedControlsHeightLimit = size.height >= 1000 ? 360 : 250
        if size.width <= size.height {
            arrangement = .stacked
        } else if size.height < 600 || size.width < 900 {
            arrangement = .sideBySideShort
        } else {
            arrangement = .sideBySide
        }
    }
}
