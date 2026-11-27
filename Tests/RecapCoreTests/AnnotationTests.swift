import Foundation
#if canImport(CoreGraphics)
// On Apple platforms CGRect(x:y:width:height:) and friends live here, not in Foundation.
import CoreGraphics
#endif
import Testing
@testable import RecapCore

@Suite struct AnnotationStoreTests {
    func line(_ x: Double) -> Annotation {
        Annotation(shape: .stroke([CGPoint(x: x, y: 0), CGPoint(x: x, y: 10)]), color: .red, width: 4)
    }

    @Test func undoRedoAndClear() {
        var store = AnnotationStore()
        store.add(line(1))
        store.add(line(2))
        #expect(store.items.count == 2)

        store.undo()
        #expect(store.items.count == 1)
        store.redo()
        #expect(store.items.count == 2)

        store.clear()
        #expect(store.items.isEmpty)
        store.undo()  // clearing can be undone
        #expect(store.items.count == 2)

        store.undo()
        store.add(line(3))  // a new drawing drops the redo history
        #expect(!store.canRedo)
        #expect(store.items.count == 2)
    }

    @Test func fadingInkExpiresAndSkipsUndo() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var store = AnnotationStore()
        store.add(line(1))
        store.add(Annotation(shape: .stroke([.zero, CGPoint(x: 5, y: 5)]), color: .red, width: 3, glows: true, createdAt: t0, lifetime: 1.5))
        #expect(store.hasFadingItems)

        let laser = store.items[1]
        #expect(laser.visibility(at: t0.addingTimeInterval(0.5)) == 1)
        #expect(abs(laser.visibility(at: t0.addingTimeInterval(1.2)) - 0.5) < 1e-6)
        #expect(laser.visibility(at: t0.addingTimeInterval(2)) == 0)

        let removedEarly = store.purgeExpired(at: t0.addingTimeInterval(1))
        #expect(!removedEarly)
        let removedLater = store.purgeExpired(at: t0.addingTimeInterval(1.5))
        #expect(removedLater)
        #expect(store.items.count == 1)
        #expect(!store.hasFadingItems)

        // The laser added no undo step, so one undo removes the permanent line.
        store.undo()
        #expect(store.items.isEmpty)
    }

    @Test func geometry() {
        let r = AnnotationGeometry.rect(from: CGPoint(x: 10, y: 50), to: CGPoint(x: 40, y: 10))
        #expect(r == CGRect(x: 10, y: 10, width: 30, height: 40))
        let sq = AnnotationGeometry.rect(from: CGPoint(x: 10, y: 50), to: CGPoint(x: 40, y: 10), square: true)
        #expect(sq == CGRect(x: 10, y: 10, width: 40, height: 40))

        // Arrow pointing right: both head corners sit behind the tip, one above and one below.
        let (a, b) = AnnotationGeometry.arrowHead(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0), size: 20)
        #expect(a.x < 100 && b.x < 100)
        #expect(abs(Double(a.y + b.y)) < 1e-9 && a.y != 0)

        let pts = (0...10).map { CGPoint(x: Double($0), y: 0) }
        let thin = AnnotationGeometry.thinned(pts, minDistance: 3)
        #expect(thin.first == pts.first && thin.last == pts.last)
        #expect(thin.count < pts.count)
    }
}
