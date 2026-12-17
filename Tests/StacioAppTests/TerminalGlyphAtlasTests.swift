import Metal
@testable import SwiftTerm
import XCTest

final class TerminalGlyphAtlasTests: XCTestCase {
    func testGlyphColorsAndPaddingSurviveShadowExpansionTextureGrowthAndReset() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        for format in [GlyphAtlasFormat.grayscale, .bgra] {
            let atlas = try XCTUnwrap(GlyphAtlas(device: device, size: 256, maxSize: 512, format: format))
            let glyph = try XCTUnwrap(atlas.ensureRegion(width: 2, height: 2))
            let pixels: [UInt8] = Array(1...16)
            atlas.write(region: glyph, pixels: pixels, width: 2, height: 2)
            let topLeft: [UInt8] = format == .grayscale ? [12] : [9, 10, 11, 12]
            let bottomRight: [UInt8] = format == .grayscale ? [8] : [5, 6, 7, 8]
            func pixel(_ x: Int, _ y: Int) -> [UInt8] {
                var bytes = [UInt8](repeating: 0, count: format.bytesPerPixel)
                bytes.withUnsafeMutableBytes { raw in
                    atlas.texture.getBytes(
                        raw.baseAddress!, bytesPerRow: raw.count,
                        from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0
                    )
                }
                return bytes
            }
            func checkGlyph() {
                XCTAssertEqual(pixel(glyph.x, glyph.y), topLeft)
                XCTAssertEqual(pixel(glyph.x - 1, glyph.y - 1), topLeft)
                XCTAssertEqual(pixel(glyph.x + 2, glyph.y + 2), bottomRight)
            }
            checkGlyph()
            let second = try XCTUnwrap(atlas.ensureRegion(width: 253, height: 100))
            let fill = [UInt8](repeating: 42, count: 253 * 100 * 4)
            atlas.write(region: second, pixels: fill, width: 253, height: 100)
            XCTAssertEqual(atlas.size, 256)
            checkGlyph()
            _ = try XCTUnwrap(atlas.ensureRegion(width: 300, height: 10))
            XCTAssertEqual(atlas.size, 512)
            checkGlyph()
            XCTAssertEqual(pixel(second.x, second.y + 99), [UInt8](repeating: 42, count: format.bytesPerPixel))
            _ = try XCTUnwrap(atlas.ensureRegion(width: 510, height: 510))
            XCTAssertTrue(atlas.didReset)
            XCTAssertEqual(pixel(glyph.x, glyph.y), [UInt8](repeating: 0, count: format.bytesPerPixel))
        }
    }

    func testFirstGlyphCanGrowAnEmptyAtlas() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let atlas = try XCTUnwrap(GlyphAtlas(device: device, size: 256, maxSize: 512))
        let glyph = try XCTUnwrap(atlas.ensureRegion(width: 300, height: 3))
        XCTAssertEqual(atlas.size, 512)
        atlas.write(region: glyph, pixels: [UInt8](repeating: 77, count: 300 * 3 * 4), width: 300, height: 3)
    }
}
