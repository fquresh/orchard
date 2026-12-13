// One environment value for a picture that a process draws off screen, with no window server.
import SwiftUI

/// The key of `EnvironmentValues.offscreenPicture`. A plain key: the `@Entry` macro needs Xcode.
private struct OffscreenPictureKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// `true` when the views draw into a bitmap off screen. Such a picture has no glass and reads no Metal layer.
    /// So the palette draws its plain surface, and the terminal pane uses the CoreGraphics renderer.
    public var offscreenPicture: Bool {
        get { self[OffscreenPictureKey.self] }
        set { self[OffscreenPictureKey.self] = newValue }
    }
}
