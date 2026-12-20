import Foundation

enum IndependentSwiftProjectSource {
    private enum Style { case notebook, checklist, form }

    static func notebook(title: String, typeface: String, mode: String, accent: String, sizing: String) throws -> String {
        try project(title: title, style: .notebook, typeface: typeface, mode: mode, accent: accent, sizing: sizing)
    }

    static func checklist(title: String, typeface: String, mode: String, accent: String, sizing: String) throws -> String {
        try project(title: title, style: .checklist, typeface: typeface, mode: mode, accent: accent, sizing: sizing)
    }

    static func form(title: String, typeface: String, mode: String, accent: String, sizing: String) throws -> String {
        try project(title: title, style: .form, typeface: typeface, mode: mode, accent: accent, sizing: sizing)
    }

    private static func project(title: String, style: Style, typeface: String, mode: String, accent: String, sizing: String) throws -> String {
        let detailTitle: String
        let actionTitle: String
        let fields: [[String: Any]]
        switch style {
        case .notebook:
            detailTitle = "Note"
            actionTitle = "View Note"
            fields = [["id": "note", "label": "Your note", "placeholder": "Write a note"]]
        case .checklist:
            detailTitle = "Item"
            actionTitle = "Add Item"
            fields = [["id": "items", "label": "Add an item", "placeholder": "New item"]]
        case .form:
            detailTitle = "Summary"
            actionTitle = "View Summary"
            fields = [
                ["id": "name", "label": "Name", "placeholder": "Enter a name"],
                ["id": "quantity", "label": "Quantity", "placeholder": "Enter a number", "kind": "number", "initialValue": "1"],
                ["id": "reminder", "label": "Reminder", "placeholder": "", "kind": "toggle"],
                ["id": "priority", "label": "Priority", "placeholder": "", "kind": "choice", "choices": ["Normal", "High", "Low"]]
            ]
        }
        let configuration: [String: Any] = [
            "title": title,
            "layout": style == .checklist ? "checklist" : "form",
            "detailTitle": detailTitle,
            "actionTitle": actionTitle,
            "fields": fields,
            "listTitle": "Checklist", "emptyText": "Add your first item to get started.",
            "completionTitle": "Completed",
            "appearance": ["typeface": typeface, "mode": mode,
                           "accent": accent,
                           "sizing": sizing]
        ]
        let json = try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys, .withoutEscapingSlashes])
        let literal = String(reflecting: String(decoding: json, as: UTF8.self))
        let source = """
            // This project uses Embedded Swift and GitKittie's native SwiftUI runtime.
            // Stable field identifiers preserve saved values between builds.
            @_cdecl("gk_project_configuration")
            public func configuration(_ size: UnsafeMutablePointer<Int32>) -> UnsafePointer<UInt8> {
                let description: StaticString = \(literal)
                size.pointee = Int32(description.utf8CodeUnitCount)
                return description.utf8Start
            }

            @_cdecl("gk_project_validate")
            public func validate(_ text: UnsafePointer<UInt8>, _ count: Int32) -> Int32 {
                for index in 0..<Int(count) {
                    let byte = text[index]
                    if byte != 32 && byte != 9 && byte != 10 && byte != 13 { return 1 }
                }
                return 0
            }
            """
        return source + "\n"
    }

    static let notebookTests = tests(names: ["Empty notes cannot be opened", "Whitespace-only notes cannot be opened", "Written notes can be opened"])
    static let checklistTests = tests(names: ["Empty items are rejected", "Whitespace-only items are rejected", "Written items can be added"])
    static let formTests = tests(names: ["Empty form values are rejected", "Whitespace-only form values are rejected", "Written form values are accepted"])

    private static func tests(names: [String]) -> String {
        """

        @_cdecl("gk_project_test_count")
        public func testCount() -> Int32 { 3 }

        @_cdecl("gk_project_test_name")
        public func testName(_ index: Int32, _ size: UnsafeMutablePointer<Int32>) -> UnsafePointer<UInt8> {
            let name: StaticString
            switch index {
            case 0: name = "\(names[0])"
            case 1: name = "\(names[1])"
            default: name = "\(names[2])"
            }
            size.pointee = Int32(name.utf8CodeUnitCount)
            return name.utf8Start
        }

        @_cdecl("gk_project_test_run")
        public func runTest(_ index: Int32) -> Int32 {
            let text: StaticString
            let expected: Int32
            switch index {
            case 0: text = ""; expected = 0
            case 1: text = " \\t\\n"; expected = 0
            case 2: text = "A saved note"; expected = 1
            default: return 0
            }
            return validate(text.utf8Start, Int32(text.utf8CodeUnitCount)) == expected ? 1 : 0
        }
        """ + "\n"
    }
}
