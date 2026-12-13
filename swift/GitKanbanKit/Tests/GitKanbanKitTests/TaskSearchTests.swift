import XCTest
@testable import GitKanbanKit

final class TaskSearchTests: XCTestCase {
    func testTheTaskWithTheNumberComesFirst() {
        func score(_ id: String, _ title: String = "", body: String = "") -> Int? {
            TaskSearch.score(id: id, title: title, others: [], body: body, query: "732")
        }
        let own = score("ARVIK-732", "Rocky cliffs")
        let inID = score("ARVIK-7321", "Something")
        let inTitle = score("ARVIK-800", "Follow-up to 732")
        let inBody = score("ARVIK-801", "Other", body: "See ARVIK-732.")
        let partOfNumber = score("ARVIK-802", "Other", body: "1732 rows")
        XCTAssertEqual(own, 1000)
        XCTAssertGreaterThan(own!, inID!)
        XCTAssertGreaterThan(inID!, inTitle!)
        XCTAssertGreaterThan(inTitle!, inBody!)
        XCTAssertGreaterThan(inBody!, partOfNumber!)
        XCTAssertNil(score("ARVIK-803", "Unrelated", body: "nothing here"))
    }

    func testANumberWithLeadingZerosIsTheSameTask() {
        XCTAssertTrue(TaskSearch.isTaskNumber("732", of: "gitkittie-0732"))
        XCTAssertTrue(TaskSearch.isTaskNumber("0732", of: "arvik-732"))
        XCTAssertFalse(TaskSearch.isTaskNumber("732", of: "arvik-1732"))
        XCTAssertFalse(TaskSearch.isTaskNumber("732", of: "732"))
        XCTAssertFalse(TaskSearch.isTaskNumber("cliff", of: "arvik-732"))
    }

    func testWholeWordsBeatPartsOfWords() {
        XCTAssertTrue(TaskSearch.containsWhole("732", in: "fix (732) now"))
        XCTAssertFalse(TaskSearch.containsWhole("732", in: "row 1732"))
        XCTAssertTrue(TaskSearch.containsWhole("732", in: "1732 and 732"))
    }
}
