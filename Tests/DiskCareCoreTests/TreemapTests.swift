import CoreGraphics
import Testing
@testable import DiskCareCore

@Suite struct TreemapTests {
    @Test func areasAreProportionalAndTileTheRectangle() {
        let values: [Double] = [30.7, 12.5, 6.7, 3.0, 2.0, 2.0, 1.9]
        let area = CGRect(x: 0, y: 0, width: 3.2, height: 1)
        let rects = Treemap.squarify(values, in: area)
        #expect(rects.count == values.count)
        let total = values.reduce(0, +)
        for (value, rect) in zip(values, rects) {
            #expect(abs(Double(rect.width * rect.height) - value / total * 3.2) < 1e-9)
            #expect(area.insetBy(dx: -1e-9, dy: -1e-9).contains(rect))
        }
        // No two tiles overlap.
        for i in rects.indices {
            for j in rects.indices where j > i {
                let overlap = rects[i].intersection(rects[j])
                #expect(overlap.isNull || overlap.width * overlap.height < 1e-9)
            }
        }
    }

    @Test func zeroValuesTakeNoRoomAndNeverGiveNaN() {
        let values: [Double] = [5, 3, 0, 2, 0, 0]
        let rects = Treemap.squarify(values, in: CGRect(x: 0, y: 0, width: 3, height: 1))
        #expect(rects.count == values.count)
        #expect(rects.allSatisfy { $0.minX.isFinite && $0.minY.isFinite && $0.width.isFinite && $0.height.isFinite })
        #expect(rects[2] == .zero && rects[4] == .zero && rects[5] == .zero)
        let covered = rects.reduce(0.0) { $0 + Double($1.width * $1.height) }
        #expect(abs(covered - 3) < 1e-9)
    }

    @Test func emptyOrZeroValuesGiveEmptyRectangles() {
        #expect(Treemap.squarify([], in: CGRect(x: 0, y: 0, width: 1, height: 1)).isEmpty)
        #expect(Treemap.squarify([0, 0], in: CGRect(x: 0, y: 0, width: 1, height: 1)) == [.zero, .zero])
    }
}
