import Foundation
import DictationDomain

extension LearningStore {
    public func saveSource(_ source: SourceRecord) throws {
        guard !source.id.isEmpty, !source.kind.isEmpty, !source.name.isEmpty else { throw CoreError.invalidSource }
        try db.execute("INSERT INTO sources(id,kind,name,url,entry_id,version,checksum,license_name,license_text,license_url,attribution,modifications,rights_status,retrieved_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)", [
            .text(source.id), .text(source.kind), .text(source.name), .optional(source.url), .optional(source.entryID), .optional(source.version),
            .optional(source.checksum), .optional(source.licenseName), .optional(source.licenseText), .optional(source.licenseURL),
            .optional(source.attribution), .optional(source.modifications), .text(source.rightsStatus.rawValue), .integer(nowMilliseconds())
        ])
    }
    public func source(id: String) throws -> SourceRecord {
        guard let row = try db.rows("SELECT * FROM sources WHERE id=?", [.text(id)]).first,
              let status = ReviewStatus(rawValue: try row.text("rights_status")) else { throw CoreError.notFound }
        return try SourceRecord(id: row.text("id"), kind: row.text("kind"), name: row.text("name"), url: row.optional("url"), entryID: row.optional("entry_id"),
            version: row.optional("version"), checksum: row.optional("checksum"), licenseName: row.optional("license_name"), licenseText: row.optional("license_text"),
            licenseURL: row.optional("license_url"), attribution: row.optional("attribution"), modifications: row.optional("modifications"), rightsStatus: status)
    }
    @discardableResult public func appendContent(wordID: String, ipa: ContentField? = nil, meaning: ContentField? = nil,
                                                sentence: ContentField? = nil, translation: ContentField? = nil) throws -> WordContent {
        try db.transaction { try appendContentInTransaction(wordID: wordID, ipa: ipa, meaning: meaning, sentence: sentence, translation: translation) }
    }
    func appendContentInTransaction(wordID: String, ipa: ContentField?, meaning: ContentField?, sentence: ContentField?, translation: ContentField?) throws -> WordContent {
        for field in [ipa, meaning, sentence, translation].compactMap({ $0 }) {
            guard !field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !field.sourceID.isEmpty else { throw CoreError.invalidContent }
        }
        _ = try word(id: wordID)
        let revision = try db.scalar("SELECT coalesce(max(revision),0)+1 FROM word_content WHERE word_id=?", [.text(wordID)])
        let id = UUID().uuidString
        var values: [SQLValue] = [.text(id), .text(wordID), .integer(revision), .integer(nowMilliseconds())]
        for field in [ipa, meaning, sentence, translation] {
            values += [.optional(field?.text), .optional(field?.sourceID), .text(field?.review.rawValue ?? "unverified")]
        }
        try db.execute("INSERT INTO word_content(id,word_id,revision,created_at,ipa,ipa_source_id,ipa_review,meaning,meaning_source_id,meaning_review,sentence,sentence_source_id,sentence_review,translation,translation_source_id,translation_review) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", values)
        return try content(id: id)
    }

    public func content(id: String) throws -> WordContent {
        guard let row = try db.rows("SELECT * FROM word_content WHERE id=?", [.text(id)]).first else { throw CoreError.notFound }
        func field(_ name: String) throws -> ContentField? {
            guard let text = row.optional(name) else { return nil }
            guard let review = ReviewStatus(rawValue: try row.text(name + "_review")) else { throw CoreError.invalidContent }
            return try ContentField(text, sourceID: row.text(name + "_source_id"), review: review)
        }
        return try WordContent(id: row.text("id"), wordID: row.text("word_id"), revision: Int(row.int("revision")),
                               ipa: field("ipa"), meaning: field("meaning"), sentence: field("sentence"), translation: field("translation"))
    }
}
