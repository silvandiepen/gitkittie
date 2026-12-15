import Foundation
import Testing
@testable import GitKanbanKit

@Suite("Review markup")
struct ReviewMarkupTests {
    private let size = CGSize(width: 1000, height: 500)

    private func pt(_ x: Double, _ y: Double) -> ReviewMarkupPoint { ReviewMarkupPoint(x: x, y: y) }

    private func sample() -> ReviewMarkupDocument {
        ReviewMarkupDocument(items: [
            ReviewMarkupItem(kind: .stroke, color: "green", points: [pt(0.1, 0.1), pt(0.2, 0.3), pt(0.4, 0.2)]),
            ReviewMarkupItem(kind: .rectangle, color: "red", weight: "bold", points: [pt(0.5, 0.5), pt(0.8, 0.9)]),
            ReviewMarkupItem(kind: .text, color: "blue", points: [pt(0.3, 0.6)], text: "Too tight", size: 1.5),
            ReviewMarkupItem(kind: .pin, color: "red", points: [pt(0.32, 0.41)], text: "Footer is clipped"),
            ReviewMarkupItem(kind: .pin, color: "green", points: [pt(0.9, 0.1)], text: "Nice"),
        ])
    }

    @Test func roundTripsThroughJSON() throws {
        let document = sample()
        let decoded = try ReviewMarkupDocument.decode(try document.encoded())
        #expect(decoded == document)
        #expect(decoded.version == ReviewMarkupDocument.currentVersion)
    }

    @Test func readsMarkupFromBeforeLabelsAndPins() throws {
        let legacy = #"""
        {"items":[
          {"kind":"stroke","color":"red","weight":"fine","points":[{"x":0,"y":0},{"x":1,"y":1}]},
          {"kind":"text","color":"blue","points":[{"x":0.2,"y":0.2}],"text":"Hi"}
        ]}
        """#
        let document = try ReviewMarkupDocument.decode(Data(legacy.utf8))
        #expect(document.version == 1)
        #expect(document.items.count == 2)
        #expect(document.items[1].size == 1)
        #expect(document.items[0].weight == "fine")
        #expect(document.pins.isEmpty)
    }

    @Test func skipsItemsOfAKindItDoesNotKnow() throws {
        let future = #"{"version":9,"items":[{"kind":"hologram","color":"red"},{"kind":"pin","color":"red","points":[{"x":0.5,"y":0.5}],"text":"x"}]}"#
        let document = try ReviewMarkupDocument.decode(Data(future.utf8))
        #expect(document.items.map(\.kind) == [.pin])
    }

    @Test func pinsAreNumberedInTheComment() {
        let comment = sample().comment(note: "  Needs work ")
        #expect(comment == """
        Needs work

        Pins on the image:
        1. Footer is clipped (left 32%, top 41%)
        2. Nice (left 90%, top 10%)
        """)
        #expect(ReviewMarkupDocument(items: [sample().items[0]]).comment(note: " Just a note ") == "Just a note")
        #expect(ReviewMarkupDocument(items: [sample().items[3]]).comment(note: "").hasPrefix("Pins on the image:\n1. Footer"))
    }

    @Test func deletingAPinRenumbersTheOthers() {
        var document = sample()
        document.items.remove(at: 3)
        #expect(document.pinLines == ["1. Nice (left 90%, top 10%)"])
    }

    @Test func smoothingKeepsEndsStaysInBoundsAndDropsPoints() {
        let jitter = (0...200).map { i -> ReviewMarkupPoint in
            let x = Double(i) / 200
            return pt(x, 0.5 + (i.isMultiple(of: 2) ? 0.0004 : -0.0004))
        }
        let result = ReviewMarkupSmoothing.smoothed(jitter)
        #expect(result.first == jitter.first)
        #expect(result.last == jitter.last)
        #expect(result.count < 10)
        for point in result {
            #expect((0.0...1.0).contains(point.x) && (0.0...1.0).contains(point.y))
            #expect(point.y > 0.499 && point.y < 0.501)
        }
    }

    @Test func smoothingKeepsTheShapeOfACurveWithinBounds() {
        let circle = (0...720).map { i -> ReviewMarkupPoint in
            let a = Double(i) / 720 * 2 * .pi
            return pt(0.5 + 0.4 * cos(a), 0.5 + 0.4 * sin(a))
        }
        let result = ReviewMarkupSmoothing.smoothed(circle)
        #expect(result.count <= ReviewMarkupSmoothing.maxPoints)
        #expect(result.count > 12)
        for point in result {
            #expect(point.x >= 0.1 - 1e-9 && point.x <= 0.9 + 1e-9 && point.y >= 0.1 - 1e-9 && point.y <= 0.9 + 1e-9)
            #expect(abs(hypot(point.x - 0.5, point.y - 0.5) - 0.4) < 0.01)
        }
    }

    @Test func smoothingLeavesShortStrokesAlone() {
        let dot = [pt(0.5, 0.5)]
        #expect(ReviewMarkupSmoothing.smoothed(dot) == dot)
        let pair = [pt(0.1, 0.1), pt(0.9, 0.9)]
        #expect(ReviewMarkupSmoothing.smoothed(pair) == pair)
    }

    @Test func eraserHitsWhatItTouches() {
        let stroke = ReviewMarkupItem(kind: .stroke, color: "red", points: [pt(0.1, 0.5), pt(0.9, 0.5)])
        #expect(ReviewMarkupGeometry.hits(stroke, at: CGPoint(x: 500, y: 252), radius: 8, in: size))
        #expect(!ReviewMarkupGeometry.hits(stroke, at: CGPoint(x: 500, y: 300), radius: 8, in: size))
        let box = ReviewMarkupItem(kind: .rectangle, color: "red", points: [pt(0.2, 0.2), pt(0.8, 0.8)])
        #expect(ReviewMarkupGeometry.hits(box, at: CGPoint(x: 200, y: 250), radius: 8, in: size))
        #expect(!ReviewMarkupGeometry.hits(box, at: CGPoint(x: 500, y: 250), radius: 8, in: size))
        let ellipse = ReviewMarkupItem(kind: .ellipse, color: "red", points: [pt(0.2, 0.2), pt(0.8, 0.8)])
        #expect(ReviewMarkupGeometry.hits(ellipse, at: CGPoint(x: 800, y: 250), radius: 8, in: size))
        #expect(!ReviewMarkupGeometry.hits(ellipse, at: CGPoint(x: 500, y: 250), radius: 8, in: size))
        let pin = ReviewMarkupItem(kind: .pin, color: "red", points: [pt(0.5, 0.5)], text: "x")
        #expect(ReviewMarkupGeometry.hits(pin, at: CGPoint(x: 505, y: 255), radius: 4, in: size))
        #expect(!ReviewMarkupGeometry.hits(pin, at: CGPoint(x: 600, y: 255), radius: 4, in: size))
    }

    @Test func labelsStayInsideTheImageAndResizeWithTheirHandle() {
        var label = ReviewMarkupItem(kind: .text, color: "blue", points: [pt(0.99, 0.99)], text: "Hello there")
        let rect = ReviewMarkupGeometry.labelRect(label, in: size)
        #expect(rect.maxX <= size.width + 0.001 && rect.maxY <= size.height + 0.001)
        label.points = [pt(0.1, 0.1)]
        let handle = ReviewMarkupGeometry.handleCenter(label, in: size)
        let doubled = ReviewMarkupGeometry.size(forHandleAt: CGPoint(x: 100 + (handle.x - 100) * 2, y: handle.y),
                                                of: label, in: size)
        #expect(abs(doubled - 2) < 0.05)
        label.text = String(repeating: "W", count: ReviewMarkupItem.textLimit)
        label.size = 5
        #expect(ReviewMarkupGeometry.labelRect(label, in: size).width <= size.width * 0.9 + 0.001)
    }

    @Test func hairlineIsThinnerThanFineButLabelsKeepTheFineSize() {
        let fine = ReviewMarkupItem(kind: .stroke, color: "red", weight: "fine", points: [pt(0.1, 0.5), pt(0.9, 0.5)])
        var hairline = fine
        hairline.weight = "hairline"
        #expect(ReviewMarkupGeometry.lineWidth(hairline, in: size) < ReviewMarkupGeometry.lineWidth(fine, in: size) / 2)
        var label = ReviewMarkupItem(kind: .text, color: "blue", weight: "fine", points: [pt(0.4, 0.4)], text: "Too tight")
        let fineFont = ReviewMarkupGeometry.fontSize(label, in: size)
        label.weight = "hairline"
        #expect(ReviewMarkupGeometry.fontSize(label, in: size) == fineFont)
    }

    // MARK: Selecting

    @Test func aThinStrokeIsHitWithinTheTouchTolerance() {
        let stroke = ReviewMarkupItem(kind: .stroke, color: "red", weight: "fine", points: [pt(0.1, 0.5), pt(0.9, 0.5)])
        let items = [stroke]
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 500, y: 270), radius: 22, in: size)?.id == stroke.id)
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 500, y: 290), radius: 22, in: size) == nil)
        // Zoomed out the same tolerance covers more of the image.
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 500, y: 290), radius: 44, in: size)?.id == stroke.id)
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 50, y: 250), radius: 22, in: size) == nil)
    }

    @Test func shapesAreHitOnTheirEdgesAndLabelsAndPinsOnTheirBody() {
        let box = ReviewMarkupItem(kind: .rectangle, color: "red", points: [pt(0.2, 0.2), pt(0.8, 0.8)])
        let arrow = ReviewMarkupItem(kind: .arrow, color: "red", points: [pt(0.1, 0.1), pt(0.3, 0.1)])
        let label = ReviewMarkupItem(kind: .text, color: "blue", points: [pt(0.4, 0.4)], text: "Too tight")
        let pin = ReviewMarkupItem(kind: .pin, color: "red", points: [pt(0.9, 0.9)], text: "x")
        let items = [box, arrow, label, pin]
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 200, y: 250), radius: 8, in: size)?.id == box.id)
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 200, y: 52), radius: 8, in: size)?.id == arrow.id)
        let inside = ReviewMarkupGeometry.labelRect(label, in: size)
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: inside.midX, y: inside.midY), radius: 8, in: size)?.id == label.id)
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 905, y: 452), radius: 8, in: size)?.id == pin.id)
        #expect(ReviewMarkupGeometry.topmost(in: items, at: CGPoint(x: 600, y: 60), radius: 8, in: size) == nil)
    }

    @Test func theTopmostItemWinsWhereTwoOverlap() {
        let under = ReviewMarkupItem(kind: .stroke, color: "red", points: [pt(0.1, 0.5), pt(0.9, 0.5)])
        let over = ReviewMarkupItem(kind: .line, color: "blue", points: [pt(0.1, 0.5), pt(0.9, 0.5)])
        #expect(ReviewMarkupGeometry.topmost(in: [under, over], at: CGPoint(x: 500, y: 250), radius: 8, in: size)?.id == over.id)
        #expect(ReviewMarkupGeometry.topmost(in: [over, under], at: CGPoint(x: 500, y: 250), radius: 8, in: size)?.id == under.id)
    }

    @Test func movingAnItemKeepsItInsideTheImage() {
        let box = ReviewMarkupItem(kind: .rectangle, color: "red", points: [pt(0.2, 0.2), pt(0.4, 0.4)])
        let moved = box.translated(dx: 0.1, dy: -0.05)
        #expect(abs(moved.points[0].x - 0.3) < 1e-9 && abs(moved.points[1].y - 0.35) < 1e-9)
        let pushed = box.translated(dx: 5, dy: -5)
        #expect(abs(pushed.points[1].x - 1) < 1e-9 && abs(pushed.points[0].y) < 1e-9)
        #expect(abs((pushed.points[1].x - pushed.points[0].x) - 0.2) < 1e-9)
    }

    @Test func boundsAndHandlesFollowTheKind() {
        let arrow = ReviewMarkupItem(kind: .arrow, color: "red", points: [pt(0.1, 0.2), pt(0.3, 0.6)])
        let box = ReviewMarkupGeometry.bounds(arrow, in: size)
        #expect(box.contains(CGPoint(x: 100, y: 100)) && box.contains(CGPoint(x: 300, y: 300)))
        #expect(ReviewMarkupGeometry.handles(arrow, in: size).count == 2)
        let stroke = ReviewMarkupItem(kind: .stroke, color: "red", points: [pt(0.1, 0.2), pt(0.3, 0.6)])
        #expect(ReviewMarkupGeometry.handles(stroke, in: size).isEmpty)
        let pin = ReviewMarkupItem(kind: .pin, color: "red", points: [pt(0.5, 0.5)], text: "x")
        #expect(ReviewMarkupGeometry.bounds(pin, in: size).contains(CGPoint(x: 500, y: 250)))
    }

    @Test func aViewportPointBecomesASpotOnThePictureAtAnyZoom() throws {
        // A picture drawn at twice its size and panned: its rect starts left of the viewport.
        let zoomed = CGRect(x: -100, y: 50, width: 400, height: 200)
        let spot = try #require(ReviewMarkupGeometry.normalized(CGPoint(x: 100, y: 100), in: zoomed))
        #expect(abs(spot.x - 0.5) < 0.0001 && abs(spot.y - 0.25) < 0.0001)
        // The same spot of the fitted picture is the same pair of numbers.
        let fitted = CGRect(x: 10, y: 10, width: 200, height: 100)
        let same = try #require(ReviewMarkupGeometry.normalized(CGPoint(x: 110, y: 35), in: fitted))
        #expect(abs(same.x - 0.5) < 0.0001 && abs(same.y - 0.25) < 0.0001)
        #expect(ReviewMarkupGeometry.normalized(CGPoint(x: 5, y: 5), in: fitted) == nil)
        #expect(ReviewMarkupGeometry.normalized(CGPoint(x: 5, y: 5), in: .zero) == nil)
    }
}
