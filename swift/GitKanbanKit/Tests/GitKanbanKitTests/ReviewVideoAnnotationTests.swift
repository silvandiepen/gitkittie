import Foundation
import GitKittieKit
import Testing
@testable import GitKanbanKit

@Suite("Review video annotations")
struct ReviewVideoAnnotationTests {
    private func pt(_ x: Double, _ y: Double) -> ReviewMarkupPoint { ReviewMarkupPoint(x: x, y: y) }

    private func sample(time: Double = 12.4, note: String = "The button jumps here.") -> ReviewVideoAnnotation {
        ReviewVideoAnnotation(time: time, note: note, items: [
            ReviewMarkupItem(kind: .arrow, color: "red", points: [pt(0.2, 0.3), pt(0.45, 0.5)]),
            ReviewMarkupItem(kind: .pin, color: "blue", points: [pt(0.5, 0.625)], text: "Too dark"),
            ReviewMarkupItem(kind: .stroke, color: "green", points: [pt(0.1, 0.2), pt(0.3, 0.1), pt(0.25, 0.4)]),
            ReviewMarkupItem(kind: .text, color: "yellow", points: [pt(0.05, 0.8)], text: "Late"),
        ])
    }

    // MARK: Time

    @Test(arguments: [
        (0.0, "0:00.0"), (4.04, "0:04.0"), (12.4, "0:12.4"), (59.96, "1:00.0"),
        (61.25, "1:01.3"), (754.9, "12:34.9"), (3723.46, "1:02:03.5"), (-3, "0:00.0"), (Double.nan, "0:00.0"),
    ])
    func formatsTimesAsMinutesSecondsAndTenths(seconds: Double, label: String) {
        #expect(ReviewVideoTime.label(seconds) == label)
    }

    @Test func showsAroundItsTime() {
        let annotation = ReviewVideoAnnotation(time: 10, items: [ReviewMarkupItem(kind: .line, color: "red", points: [pt(0, 0), pt(1, 1)])])
        #expect(!annotation.isShown(at: 9.5))
        #expect(annotation.isShown(at: 9.97), "a seek that lands a frame short still shows it")
        #expect(annotation.isShown(at: 10))
        #expect(annotation.isShown(at: 12))
        #expect(!annotation.isShown(at: 12.1))

        let set = ReviewVideoAnnotations([ReviewVideoAnnotation(time: 30, note: "b"), annotation, ReviewVideoAnnotation(time: 11, note: "c")])
        #expect(set.shown(at: 11.5).map(\.time) == [10, 11])
        #expect(set.shown(at: 31).map(\.note) == ["b"])
    }

    // MARK: Positions

    @Test func fitsTheVideoInsideTheViewAndKeepsPositionsOnTheFrame() {
        // A 16:9 video in a square view: bands above and below.
        let wide = ReviewVideoFrame.fittedRect(natural: CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 800, height: 800))
        #expect(wide == CGRect(x: 0, y: 175, width: 800, height: 450))
        // A portrait phone recording in a wide window: bands left and right.
        let tall = ReviewVideoFrame.fittedRect(natural: CGSize(width: 1080, height: 1920), in: CGRect(x: 0, y: 0, width: 1000, height: 480))
        #expect(tall == CGRect(x: 365, y: 0, width: 270, height: 480))

        let spot = ReviewVideoFrame.normalized(CGPoint(x: 400, y: 400), in: wide)
        #expect(spot == pt(0.5, 0.5))
        // The same spot after the window is resized lands on the same place of the picture.
        let resized = ReviewVideoFrame.fittedRect(natural: CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 1600, height: 1200))
        #expect(ReviewVideoFrame.point(spot, in: resized) == CGPoint(x: 800, y: 600))
        // Outside the picture (in a band) is held to its edge.
        #expect(ReviewVideoFrame.normalized(CGPoint(x: -20, y: 100), in: wide) == pt(0, 0))
        #expect(ReviewVideoFrame.normalized(CGPoint(x: 900, y: 790), in: wide) == pt(1, 1))
        // An unknown size: the whole view.
        #expect(ReviewVideoFrame.fittedRect(natural: .zero, in: CGRect(x: 0, y: 0, width: 10, height: 20)) == CGRect(x: 0, y: 0, width: 10, height: 20))
    }

    // MARK: Encoding

    @Test func roundTripsThroughJSONInTimeOrder() throws {
        let later = sample(time: 40, note: "Later")
        let earlier = sample(time: 3.25, note: "Earlier")
        let set = ReviewVideoAnnotations([later, earlier])
        #expect(set.annotations.map(\.note) == ["Earlier", "Later"])
        let decoded = try ReviewVideoAnnotations.decode(try set.encoded())
        #expect(decoded == set)
        #expect(decoded.annotations[0].items == earlier.items)
        #expect(decoded.version == ReviewVideoAnnotations.currentVersion)
    }

    @Test func readsAnnotationsWithMarksOfAKindItDoesNotKnow() throws {
        let json = #"""
        {"annotations":[{"time":2.5,"items":{"version":2,"items":[
          {"kind":"arrow","color":"red","points":[{"x":0.1,"y":0.1},{"x":0.2,"y":0.2}]},
          {"kind":"sparkle","color":"red","points":[]}
        ]}}]}
        """#
        let set = try ReviewVideoAnnotations.decode(Data(json.utf8))
        #expect(set.version == 1)
        #expect(set.annotations.count == 1)
        #expect(set.annotations[0].note == "")
        #expect(set.annotations[0].items.map(\.kind) == [.arrow])
    }

    @Test func savesReplacesAndDropsEmptyAnnotations() {
        var set = ReviewVideoAnnotations()
        var annotation = sample(time: 5)
        set.save(annotation)
        set.save(sample(time: 1))
        #expect(set.annotations.map(\.time) == [1, 5])
        annotation.time = 0.5
        annotation.note = "Moved"
        set.save(annotation)
        #expect(set.annotations.map(\.note) == ["Moved", "The button jumps here."])
        annotation.items = []
        annotation.note = "  "
        set.save(annotation)
        #expect(set.count == 1, "an annotation with nothing left in it is removed")
        set.remove(set.annotations[0].id)
        #expect(set.isEmpty)
    }

    // MARK: What the agent gets

    @Test func writesTheTimeNoteAndPositionsInTheComment() {
        let text = sample().commentText
        #expect(text == """
        Video annotation at 0:12.4 (12.400 s)
        The button jumps here.

        Marks on the frame (left and top as % of the video frame):
        1. Red arrow from left 20.0%, top 30.0% to left 45.0%, top 50.0%
        2. Blue pin 1 at left 50.0%, top 62.5%: Too dark
        3. Green freehand line from left 10.0%, top 20.0% to left 25.0%, top 40.0%, within left 10.0%–30.0%, top 10.0%–40.0%
        4. Yellow label "Late" at left 5.0%, top 80.0%
        """)
        #expect(ReviewVideoAnnotation(time: 3, note: "Just a note").commentText == "Video annotation at 0:03.0 (3.000 s)\nJust a note")
    }

    @Test func readsItsOwnCommentBack() throws {
        let annotation = sample(time: 75.125, note: "Two lines\nof note")
        let reading = try #require(ReviewVideoAnnotation.parse(annotation.commentText))
        #expect(reading.time == 75.125)
        #expect(reading.timeLabel == "1:15.1")
        #expect(reading.note == "Two lines\nof note")
        #expect(reading.marks == annotation.markLines)
        #expect(reading.marks.count == 4)

        let bare = try #require(ReviewVideoAnnotation.parse(ReviewVideoAnnotation(time: 1, items: sample().items).commentText))
        #expect(bare.note == "")
        #expect(bare.marks.count == 4)

        #expect(ReviewVideoAnnotation.parse("Longer ears") == nil)
        #expect(ReviewVideoAnnotation.parse("Video annotation at noon") == nil)
        #expect(ReviewVideoAnnotation.parse("Video annotation at 0:01.0 (soon s)") == nil)
    }

    @Test @MainActor func agentsSeeTheAnnotationAsStructuredData() throws {
        let annotation = sample()
        let comments = AgentBoard.comments([
            ReviewComment(by: "sil", at: "2026-12-14T10:00:00Z", text: "Faster, please"),
            ReviewComment(by: "sil", at: "2026-12-14T10:00:00Z", text: annotation.commentText,
                          image: "annotations/intro-\(annotation.id.uuidString.lowercased()).png"),
        ])
        #expect(comments[0]["video_annotation"] == nil)
        let entry = try #require(comments[1]["video_annotation"] as? [String: Any])
        #expect(entry["time_seconds"] as? Double == 12.4)
        #expect(entry["time"] as? String == "0:12.4")
        #expect(entry["note"] as? String == "The button jumps here.")
        #expect((entry["marks"] as? [String])?.first == "1. Red arrow from left 20.0%, top 30.0% to left 45.0%, top 50.0%")
        #expect(entry["frame"] as? String == comments[1]["image"] as? String)
        #expect(comments[1]["text"] as? String == annotation.commentText, "the text stays readable as it is")
    }

    @Test func sendsOneCommentPerAnnotationInTimeOrder() {
        let at = Date()
        let late = ReviewVideoAnnotationAttachment(annotation: sample(time: 20, note: "Late"), png: Data([1]))
        let early = ReviewVideoAnnotationAttachment(annotation: sample(time: 2, note: "Early"), png: Data([2]))
        let edits = AppModel.videoAnnotationEdits(item: "intro", [late, early], files: ["late.png", "early.png"], by: "sil", at: at)
        #expect(edits == [
            .comment(item: "intro", by: "sil", text: early.annotation.commentText, image: "early.png", at: at),
            .comment(item: "intro", by: "sil", text: late.annotation.commentText, image: "late.png", at: at),
        ])
    }
}
