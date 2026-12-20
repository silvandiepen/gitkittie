import Foundation

extension StoreListingDraft {
    static let codexSchema = """
        {"type":"object","properties":{"subtitle":{"type":"string"},"keywords":{"type":"string"},
        "description":{"type":"string"},"privacyPolicyURL":{"type":"string"},"privacyNotes":{"type":"string"},
        "reviewNotes":{"type":"string"}},"required":["subtitle","keywords","description","privacyPolicyURL","privacyNotes","reviewNotes"],
        "additionalProperties":false}
        """

    var validProposal: Bool {
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        subtitle.count <= 30 && keywords.utf8.count <= 100 && description.count <= 4000
    }
}
