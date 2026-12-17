import AppKit
import IOSurface
import XCTest
@testable import StacioApp

@MainActor
final class GraphicsRenderSurfaceViewTests: XCTestCase {
    private func frame(_ value: UInt8, width: Int = 3) -> GraphicsFrame {
        // Neither the source nor the IOSurface stride is the packed pixel width.
        let row = [UInt8](repeating: value, count: width * 4)
        return GraphicsFrame(width: width, height: 2, bytesPerRow: width * 4 + 4,
                             pixelFormat: .bgra8Unorm,
                             pixels: Data(row + [0, 0, 0, 0] + row + [0, 0, 0, 0]))
    }

    private func pixel(_ buffer: IOSurface) -> UInt8 {
        XCTAssertEqual(buffer.lock(options: .readOnly, seed: nil), KERN_SUCCESS)
        defer { buffer.unlock(options: .readOnly, seed: nil) }
        return buffer.baseAddress.load(fromByteOffset: buffer.bytesPerRow + 4, as: UInt8.self)
    }

    func testPaddedRowsAreCopiedWithoutReusingBuffersHeldByTheCompositor() throws {
        let surface = GraphicsRenderSurfaceView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        var held: [IOSurface] = []
        defer { for buffer in held { buffer.decrementUseCount() } }
        for i in 1...3 {
            XCTAssertTrue(surface.display(frame(UInt8(i))))
            let buffer = try XCTUnwrap(surface.layer?.contents as? IOSurface)
            buffer.incrementUseCount()
            held.append(buffer)
        }
        XCTAssertTrue(surface.display(frame(4)))
        XCTAssertEqual(held.map(pixel), [1, 2, 3])
        XCTAssertFalse(surface.display(GraphicsFrame(width: 3, height: 2, bytesPerRow: 12,
                                                     pixelFormat: .bgra8Unorm, pixels: Data(count: 23))))
        XCTAssertTrue(surface.display(frame(5, width: 5)))
        XCTAssertEqual(pixel(try XCTUnwrap(surface.layer?.contents as? IOSurface)), 5)
    }

    func testAlternatingSurfacesIncludeChangesFromEveryInterveningFrame() throws {
        let surface = GraphicsRenderSurfaceView(frame: NSRect(x: 0, y: 0, width: 80, height: 60))
        var pixels = Data(count: 36)
        for index in [0, 1, 8, 4, 6, 2, 5, 3, 7] {
            pixels[index * 4] = UInt8(index + 1)
            let frame = GraphicsFrame(width: 3, height: 3, bytesPerRow: 12,
                                      pixelFormat: .bgra8Unorm, pixels: pixels)
            XCTAssertTrue(surface.display(frame, damage: CGRect(x: index % 3, y: index / 3, width: 1, height: 1)))
            let target = try XCTUnwrap(surface.layer?.contents as? IOSurface)
            XCTAssertEqual(target.lock(options: .readOnly, seed: nil), KERN_SUCCESS)
            defer { target.unlock(options: .readOnly, seed: nil) }
            for row in 0..<3 {
                let actual = Data(bytes: target.baseAddress.advanced(by: row * target.bytesPerRow), count: 12)
                XCTAssertEqual(actual, pixels.subdata(in: row * 12..<(row + 1) * 12))
            }
        }
    }

    func testFullScreenKeepsNegotiatedSizeAndPresentsLastBurstFrame() throws {
        let rect = NSRect(x: 0, y: 0, width: 640, height: 400)
        let window = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let surface = GraphicsRenderSurfaceView(frame: rect)
        var rates: [Int] = []
        var sizes: [NSSize] = []
        surface.onDisplayRefreshRateChanged = { rates.append($0) }
        window.contentView?.addSubview(surface)
        let screen = try XCTUnwrap(window.screen)
        surface.inputHandler = {
            if case .resize(let width, let height, _) = $0 { sizes.append(NSSize(width: width, height: height)) }
        }
        XCTAssertTrue(surface.submit(frame(1)))
        XCTAssertEqual(sizes.count, 1)
        surface.setFrameSize(NSSize(width: 620, height: 400))
        surface.presentDesktopFullScreen(on: screen) {}
        defer { surface.dismissDesktopFullScreen() }
        XCTAssertTrue(surface.isInFullScreenMode)
        XCTAssertEqual(rates.last, min(240, screen.maximumFramesPerSecond))
        for n in 2...100 { surface.submit(frame(UInt8(n))) }
        // An incomplete patch arriving in the same tick must not discard the last good frame.
        XCTAssertFalse(surface.submit(GraphicsFrame(width: 3, height: 2, bytesPerRow: 12,
                                                     pixelFormat: .bgra8Unorm, pixels: Data(count: 23))))
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertEqual(pixel(try XCTUnwrap(surface.layer?.contents as? IOSurface)), 100)
        XCTAssertEqual(sizes.count, 1, "A pending window resize must not leak into full screen")
        surface.submit(frame(101))
        surface.submit(frame(102, width: 4))
        surface.dismissDesktopFullScreen()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(pixel(try XCTUnwrap(surface.layer?.contents as? IOSurface)), 102)
        XCTAssertEqual(sizes.count, 1)
        surface.isHidden = true
        XCTAssertEqual(rates.last, min(15, screen.maximumFramesPerSecond))
        surface.isHidden = false
        XCTAssertEqual(rates.last, min(240, screen.maximumFramesPerSecond))
        surface.submit(frame(103, width: 4))
        surface.requestPresentation { nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(pixel(try XCTUnwrap(surface.layer?.contents as? IOSurface)), 103)
        surface.removeFromSuperview()
        surface.setFrameSize(NSSize(width: 300, height: 200))
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(sizes.count, 1)
        XCTAssertEqual(rates.last, min(15, screen.maximumFramesPerSecond))
        surface.frame = rect
        window.contentView?.addSubview(surface)
        XCTAssertEqual(rates.last, min(240, screen.maximumFramesPerSecond))
    }

    func testContinuousFramesDoNotStarveNormalWindowResizes() {
        let surface = GraphicsRenderSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        surface.preserveInitialDesktopSize = true
        var resizes = 0
        surface.inputHandler = { if case .resize = $0 { resizes += 1 } }
        surface.display(frame(1))
        surface.setFrameSize(NSSize(width: 700, height: 400))
        let until = Date().addingTimeInterval(0.2)
        while Date() < until {
            surface.display(frame(2))
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
        }
        XCTAssertEqual(resizes, 1)
    }
}
