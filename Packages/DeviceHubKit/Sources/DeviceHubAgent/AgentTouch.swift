import DeviceHubCore
import Foundation

/// One pixel of a screenshot, counted from its top-left corner.
public struct AgentPixel: Equatable, Sendable {
    public let x: Int
    public let y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

/// What the last screenshot showed: enough to turn one of its pixels into
/// a point on the target's own panel, and to notice when the screen has
/// changed shape since.
public struct AgentScreenshotBasis: Equatable, Sendable {
    public let generation: SessionGeneration
    /// Size of the image the caller was given, after turning and scaling.
    public let imageSize: PixelSize
    /// The target's panel in its own portrait pixels.
    public let nativeSize: PixelSize
    public let orientation: ScreenOrientation

    public init(
        generation: SessionGeneration,
        imageSize: PixelSize,
        nativeSize: PixelSize,
        orientation: ScreenOrientation
    ) {
        self.generation = generation
        self.imageSize = imageSize
        self.nativeSize = nativeSize
        self.orientation = orientation
    }

    private var viewport: Viewport {
        Viewport(
            origin: Point2D(x: 0, y: 0),
            size: Size2D(
                width: Double(imageSize.width),
                height: Double(imageSize.height)
            )
        )
    }

    /// The panel point under the middle of one image pixel. A pixel outside
    /// the image is refused, never moved to the nearest edge.
    ///
    /// The image is the viewport of the app's own finger mapping, so the
    /// four orientations behave exactly as they do under a finger.
    public func target(_ pixel: AgentPixel) throws -> TargetPixelPoint {
        guard
            let point = RemoteCoordinateMapper.mapInitialTouch(
                Point2D(x: Double(pixel.x) + 0.5, y: Double(pixel.y) + 0.5),
                in: viewport,
                targetPixels: nativeSize,
                orientation: orientation
            )
        else {
            throw AgentError(.outOfBounds)
        }
        return point
    }

    /// A point part of the way along a line between two image pixels.
    func target(
        from start: AgentPixel,
        to end: AgentPixel,
        fraction: Double
    ) throws -> TargetPixelPoint {
        let x = Double(start.x) + Double(end.x - start.x) * fraction + 0.5
        let y = Double(start.y) + Double(end.y - start.y) * fraction + 0.5
        guard
            let mapping = RemoteCoordinateMapper.map(
                Point2D(x: x, y: y),
                in: viewport,
                targetPixels: nativeSize,
                orientation: orientation
            )
        else {
            throw AgentError(.outOfBounds)
        }
        return mapping.point
    }
}
