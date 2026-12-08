import CoreGraphics
import DeviceHubAgent
import DeviceHubClient
import DeviceHubCore
import Foundation
import ImageIO
import Testing

/// Makes a synthetic frame: every pixel blue except a red top-left corner.
func syntheticFrame(
    width: Int,
    height: Int,
    turn: DisplayTurn = .upright,
    orientation: ScreenOrientation = .portrait,
    native: PixelSize? = nil,
    generation: SessionGeneration = SessionGeneration(rawValue: UUID()),
    receivedAt: Date = .distantPast,
    sequenceNumber: UInt64 = 1
) throws -> RemoteDisplayFrame {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let pixels = try #require(context.data)
        .bindMemory(to: UInt8.self, capacity: width * height * 4)
    for index in 0 ..< width * height {
        let red = index == 0
        pixels[index * 4] = red ? 255 : 0
        pixels[index * 4 + 1] = 0
        pixels[index * 4 + 2] = red ? 0 : 255
        pixels[index * 4 + 3] = 255
    }
    return try RemoteDisplayFrame(
        metadata: .videoFrame(FrameMetadata(
            generation: generation, sequenceNumber: sequenceNumber, receivedAt: receivedAt,
            pixelSize: native ?? PixelSize(width: width, height: height),
            orientation: orientation
        )),
        image: #require(context.makeImage()),
        displayTurn: turn
    )
}

/// The decoded PNG's size and its one red pixel, counted along the rows
/// from the top left.
private func redCorner(in png: Data) throws -> (size: PixelSize, index: Int) {
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    #expect(CGImageSourceGetType(source) as String? == "public.png")
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let context = try #require(CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let pixels = try #require(context.data)
        .bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)
    let red = try #require((0 ..< image.width * image.height).first {
        pixels[$0 * 4] > 200 && pixels[$0 * 4 + 2] < 50
    })
    return (PixelSize(width: image.width, height: image.height), red)
}

struct AgentImageTests {
    @Test(arguments: [
        (DisplayTurn.upright, 4, 2, 0, 0),
        (.clockwise, 2, 4, 1, 0),
        (.counterclockwise, 2, 4, 0, 3),
        (.half, 4, 2, 3, 1)
    ])
    func thePNGIsTheFrameTurnedUpright(
        turn: DisplayTurn, width: Int, height: Int, redX: Int, redY: Int
    ) throws {
        let frame = try syntheticFrame(width: 4, height: 2, turn: turn)

        let image = try AgentImage.png(of: frame, maxWidth: nil)

        #expect(image.size == PixelSize(width: width, height: height))
        let found = try redCorner(in: image.data)
        #expect(found.size == image.size)
        #expect(found.index == redY * width + redX)
    }

    @Test
    func aNarrowerMaximumWidthScalesTheUprightImageDown() throws {
        let frame = try syntheticFrame(width: 200, height: 100, turn: .clockwise)

        let image = try AgentImage.png(of: frame, maxWidth: 50)

        #expect(image.size == PixelSize(width: 50, height: 100))
        let source = try #require(CGImageSourceCreateWithData(image.data as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 50)
        #expect(decoded.height == 100)
    }

    @Test
    func aWiderMaximumWidthLeavesTheImageAlone() throws {
        let frame = try syntheticFrame(width: 4, height: 2)

        #expect(
            try AgentImage.png(of: frame, maxWidth: 4000).size
                == PixelSize(width: 4, height: 2)
        )
    }
}
