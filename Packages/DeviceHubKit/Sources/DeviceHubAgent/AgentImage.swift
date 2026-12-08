import CoreGraphics
import DeviceHubClient
import DeviceHubCore
import Foundation
import ImageIO

/// One upright image of a device's screen, ready to hand to a caller.
///
/// The pixels are screen contents: they are written only to the caller's
/// image file and never logged.
public struct AgentScreenshot: Sendable {
    public let png: Data
    /// Size of the image in `png`, after turning and any scaling.
    public let size: PixelSize
    public let orientation: ScreenOrientation
    /// A still screen sends no new frames, so the newest frame may be old.
    public let frameAgeMilliseconds: Int
    /// What a later touch is mapped against.
    public let basis: AgentScreenshotBasis
}

/// Turns a decoded frame into the PNG an agent is given.
public enum AgentImage {
    /// The frame turned upright with its own display turn, scaled down when
    /// it is wider than `maxWidth`, and encoded as PNG.
    public static func png(
        of frame: RemoteDisplayFrame,
        maxWidth: Int?
    ) throws -> (data: Data, size: PixelSize) {
        let image = frame.image
        let angle: Double = switch frame.displayTurn {
        case .upright: 0
        case .clockwise: -.pi / 2
        case .counterclockwise: .pi / 2
        case .half: .pi
        }
        let sideways = frame.displayTurn == .clockwise
            || frame.displayTurn == .counterclockwise
        var width = sideways ? image.height : image.width
        var height = sideways ? image.width : image.height
        if let maxWidth, maxWidth < width {
            height = max(1, Int((Double(height) * Double(maxWidth) / Double(width)).rounded()))
            width = maxWidth
        }

        let data = NSMutableData()
        guard
            width > 0, height > 0,
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ),
            let destination = CGImageDestinationCreateWithData(
                data, "public.png" as CFString, 1, nil
            )
        else {
            throw AgentError(.screenshotFailed)
        }
        // Turn about the centre, then draw the frame in its own shape.
        context.translateBy(x: Double(width) / 2, y: Double(height) / 2)
        context.rotate(by: angle)
        let drawn = sideways
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
        context.draw(
            image,
            in: CGRect(
                x: -drawn.width / 2, y: -drawn.height / 2,
                width: drawn.width, height: drawn.height
            )
        )
        guard let upright = context.makeImage() else {
            throw AgentError(.screenshotFailed)
        }
        CGImageDestinationAddImage(destination, upright, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw AgentError(.screenshotFailed)
        }
        return (data as Data, PixelSize(width: width, height: height))
    }
}
