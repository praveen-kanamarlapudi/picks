import GRDB
import XCTest
@testable import PicksCore

final class MarkStoreTests: XCTestCase {
    func testVisiblePhotosPreservesScopeOrderAndShortlistPriority() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("picks-visible-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try Catalog.open(at: url)
        try db.write { db in
            func add(_ id: String, ceremony: String = "01", style: String = "Candid",
                     hidden: Bool = false, shortlisted: Bool = false, passed: Bool = false,
                     note: String? = nil) throws {
                var photo = PhotoRecord(
                    photoID: id, ceremony: ceremony, style: style, camera: "A",
                    canonicalPath: "\(ceremony)/\(id).jpg", canonicalKind: "jpeg", hiddenDup: hidden)
                try photo.insert(db)
                if shortlisted || passed || note != nil {
                    try MarkRecord(photoPk: XCTUnwrap(photo.id), shortlisted: shortlisted,
                                   passed: passed, note: note).insert(db)
                }
            }
            try add("F", shortlisted: true, passed: true)
            try add("E", passed: true)
            try add("D", note: "Review later")
            try add("C")
            try add("B", style: "Traditional", shortlisted: true)
            try add("A", shortlisted: true)
            try add("H", hidden: true, shortlisted: true)
            try add("X", ceremony: "02", shortlisted: true)
        }

        func ids(_ view: ReviewViewMode, _ filter: AllFilter, style: String = "") throws -> [String] {
            try PhotoQuery.visiblePhotos(db: db, ceremony: "01", style: style, view: view, filter: filter)
                .map(\.photoID)
        }
        XCTAssertEqual(try ids(.all, .everything), ["A", "B", "C", "D", "E", "F"])
        XCTAssertEqual(try ids(.all, .left), ["C", "D"])
        XCTAssertEqual(try ids(.all, .passed), ["E"])
        XCTAssertEqual(try ids(.shortlist, .left), ["A", "B", "F"])
        XCTAssertEqual(try ids(.shortlist, .passed, style: "Candid"), ["A", "F"])
    }

    func testLeftFilterHidesShortlistedAndPassed() throws {
        let db = try Catalog.open(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("picks-marks-\(UUID().uuidString).sqlite"))
        try db.write { db in
            var a = PhotoRecord(photoID: "A", ceremony: "01", style: "Candid", camera: "A", canonicalPath: "A.jpg", canonicalKind: "jpeg")
            var b = PhotoRecord(photoID: "B", ceremony: "01", style: "Candid", camera: "A", canonicalPath: "B.jpg", canonicalKind: "jpeg")
            var c = PhotoRecord(photoID: "C", ceremony: "01", style: "Candid", camera: "A", canonicalPath: "C.jpg", canonicalKind: "jpeg")
            try a.insert(db)
            try b.insert(db)
            try c.insert(db)
        }
        let photos = try db.read { try PhotoRecord.order(Column("photoID")).fetchAll($0) }
        let store = MarkStore(db: db)
        try store.apply(photoPk: photos[0].id!, shortlisted: true, passed: false)
        try store.apply(photoPk: photos[1].id!, shortlisted: false, passed: true)

        let left = try PhotoQuery.visiblePhotos(db: db, ceremony: "01", style: "", view: .all, filter: .left)
        XCTAssertEqual(left.map(\.photoID), ["C"])

        let short = try PhotoQuery.visiblePhotos(db: db, ceremony: "01", style: "", view: .shortlist, filter: .everything)
        XCTAssertEqual(short.map(\.photoID), ["A"])

        let passed = try PhotoQuery.visiblePhotos(db: db, ceremony: "01", style: "", view: .all, filter: .passed)
        XCTAssertEqual(passed.map(\.photoID), ["B"])
    }

    func testUndoRestoresPriorMark() throws {
        let db = try Catalog.open(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("picks-undo-\(UUID().uuidString).sqlite"))
        let pk = try db.write { db -> Int64 in
            var a = PhotoRecord(photoID: "A", ceremony: "01", style: "Candid", camera: "A", canonicalPath: "A.jpg", canonicalKind: "jpeg")
            try a.insert(db)
            return a.id!
        }
        let store = MarkStore(db: db)
        store.pushUndo(try store.snapshot(pk))
        try store.apply(photoPk: pk, shortlisted: true, passed: false)
        XCTAssertEqual(try store.mark(for: pk)?.shortlisted, true)
        _ = try store.popUndo()
        XCTAssertEqual(try store.mark(for: pk)?.shortlisted, false)
    }

    func testNotePersists() throws {
        let db = try Catalog.open(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("picks-note-\(UUID().uuidString).sqlite"))
        let pk = try db.write { db -> Int64 in
            var a = PhotoRecord(photoID: "A", ceremony: "01", style: "Candid", camera: "A", canonicalPath: "A.jpg", canonicalKind: "jpeg")
            try a.insert(db)
            return a.id!
        }
        let store = MarkStore(db: db)
        try store.setNote(photoPk: pk, "  use this smile  ")
        XCTAssertEqual(try store.mark(for: pk)?.note, "use this smile")
        try store.setNote(photoPk: pk, "   ")
        XCTAssertNil(try store.mark(for: pk)?.note)
    }
}
