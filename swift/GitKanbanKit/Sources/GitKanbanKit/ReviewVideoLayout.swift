#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// How the Mac's review video window is sized and which speeds it offers.
public enum ReviewVideoLayout {
    /// The playback speeds offered, slowest first; 1 is "Normal".
    public static let speeds: [Float] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2]

    public static func speedName(_ rate: Float) -> String {
        rate == 1 ? "Normal" : "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
    }

    /// The window's content size for a video of `natural` size on a screen with `visible` room:
    /// the video's own proportions, at most 85% of the screen, never enlarged past its own size
    /// except that small clips are shown at least `minimumWidth` wide (up to 2×) so a phone
    /// recording is not a stamp. An unknown size gets 16:9.
    public static func windowSize(natural: CGSize, visible: CGSize, minimumWidth: CGFloat = 640) -> CGSize {
        let natural = natural.width > 0 && natural.height > 0 ? natural : CGSize(width: 1280, height: 720)
        let maxWidth = visible.width * 0.85
        let maxHeight = visible.height * 0.85
        let fit = min(maxWidth / natural.width, maxHeight / natural.height)
        var scale = min(fit, 1)
        if natural.width * scale < minimumWidth {
            scale = min(minimumWidth / natural.width, 2, fit)
        }
        return CGSize(width: (natural.width * scale).rounded(), height: (natural.height * scale).rounded())
    }
}
