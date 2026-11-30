import XCTest
@testable import Neiro

final class AvatarCropGeometryTests: XCTestCase {
    func testPreviewFitsRemainingSpaceInPortraitAndLandscape() {
        // 输入是系统安全区与实际底部操作栏布局后，GeometryReader 得到的剩余空间。
        let sizes = [
            CGSize(width: 350, height: 540),
            CGSize(width: 804, height: 158),
            CGSize(width: 260, height: 90),
            CGSize(width: 0, height: 120)
        ]
        for size in sizes {
            let diameter = AvatarCropGeometry.previewDiameter(in: size)
            XCTAssertLessThanOrEqual(diameter, size.width)
            XCTAssertLessThanOrEqual(diameter, size.height)
            XCTAssertLessThanOrEqual(diameter, 280)
        }
        XCTAssertEqual(AvatarCropGeometry.previewDiameter(in: sizes[1]), 158)
    }

    func testExportMatchesRenderedCropAtEveryPreviewDiameter() throws {
        let imageSize = CGSize(width: 1200, height: 800)
        let zoom: CGFloat = 2
        let normalizedOffset = CGSize(width: 0.3, height: -0.2)
        let crop = try XCTUnwrap(AvatarCropGeometry.cropRect(
            imageSize: imageSize, zoom: zoom, normalizedOffset: normalizedOffset
        ))
        for diameter: CGFloat in [90, 158, 280] {
            let displayScale = diameter / min(imageSize.width, imageSize.height) * zoom
            let side = diameter / displayScale
            let centerX = imageSize.width / 2 - normalizedOffset.width * diameter / displayScale
            let centerY = imageSize.height / 2 - normalizedOffset.height * diameter / displayScale
            XCTAssertEqual(crop.minX, centerX - side / 2, accuracy: 0.0001)
            XCTAssertEqual(crop.minY, centerY - side / 2, accuracy: 0.0001)
            XCTAssertEqual(crop.width, side, accuracy: 0.0001)
        }
    }

    func testDraggingToEdgesNeverExposesBlankImageArea() throws {
        for imageSize in [CGSize(width: 1200, height: 800), CGSize(width: 800, height: 1200)] {
            for zoom: CGFloat in [1, 2, 6] {
                for offset in [CGSize(width: 100, height: -100), CGSize(width: -100, height: 100)] {
                    let crop = try XCTUnwrap(AvatarCropGeometry.cropRect(
                        imageSize: imageSize, zoom: zoom, normalizedOffset: offset
                    ))
                    XCTAssertGreaterThanOrEqual(crop.minX, -0.0001)
                    XCTAssertGreaterThanOrEqual(crop.minY, -0.0001)
                    XCTAssertLessThanOrEqual(crop.maxX, imageSize.width + 0.0001)
                    XCTAssertLessThanOrEqual(crop.maxY, imageSize.height + 0.0001)
                }
            }
        }
    }

    func testInvalidImageGeometryCannotProduceAnExport() {
        XCTAssertNil(AvatarCropGeometry.cropRect(imageSize: .zero, zoom: 1, normalizedOffset: .zero))
        XCTAssertNil(AvatarCropGeometry.cropRect(imageSize: CGSize(width: 800, height: 600), zoom: 0, normalizedOffset: .zero))
        XCTAssertNil(AvatarCropGeometry.cropRect(imageSize: CGSize(width: 800, height: 600), zoom: 1, normalizedOffset: CGSize(width: CGFloat.infinity, height: 0)))
    }
}
