import Foundation
import SQLite3

struct ColmapDatabaseProgressPoller: Sendable {
    private let databasePath: URL

    init(databasePath: URL) {
        self.databasePath = databasePath
    }

    func readAttemptedPairCount() throws -> Int {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }

        let rc = sqlite3_open_v2(databasePath.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            throw NSError(domain: "ColmapDatabaseProgressPoller", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "Failed to open COLMAP database at \(databasePath.path)"
            ])
        }
        sqlite3_busy_timeout(db, 250)

        if let count = queryCount(
            db: db,
            sql: "SELECT COUNT(*) FROM (SELECT pair_id FROM matches UNION SELECT pair_id FROM two_view_geometries);"
        ) {
            return count
        }
        if let count = queryCount(db: db, sql: "SELECT COUNT(*) FROM matches;") {
            return count
        }
        if let count = queryCount(db: db, sql: "SELECT COUNT(*) FROM two_view_geometries;") {
            return count
        }
        return 0
    }

    struct KeypointStats: Sendable, Equatable {
        var imageCount: Int
        var totalKeypoints: Int
        var minKeypoints: Int

        var averageKeypoints: Int {
            imageCount > 0 ? totalKeypoints / imageCount : 0
        }
    }

    func readKeypointStats() -> KeypointStats? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }

        guard sqlite3_open_v2(databasePath.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return nil
        }
        sqlite3_busy_timeout(db, 250)

        guard let imageCount = queryCount(db: db, sql: "SELECT COUNT(*) FROM images;"), imageCount > 0 else {
            return nil
        }
        guard let total = queryCount(db: db, sql: "SELECT COALESCE(SUM(rows), 0) FROM keypoints;") else {
            return nil
        }
        let minRows = queryCount(
            db: db,
            sql: "SELECT MIN(COALESCE(k.rows, 0)) FROM images i LEFT JOIN keypoints k ON i.image_id = k.image_id;"
        ) ?? 0
        return KeypointStats(imageCount: imageCount, totalKeypoints: total, minKeypoints: minRows)
    }

    struct ImageRecord: Sendable, Equatable {
        var name: String
        var keypointCount: Int
    }

    func readImageRecords() -> [Int: ImageRecord]? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(databasePath.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else {
            return nil
        }
        sqlite3_busy_timeout(db, 250)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT i.image_id, i.name, COALESCE(k.rows, 0) FROM images i LEFT JOIN keypoints k ON i.image_id = k.image_id;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        var records: [Int: ImageRecord] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 1) else { continue }
            let name = String(cString: text)
            guard SparseSceneSnapshot.isPlainFileName(name) else { continue }
            records[Int(sqlite3_column_int64(statement, 0))] = ImageRecord(
                name: name,
                keypointCount: Int(sqlite3_column_int64(statement, 2))
            )
        }
        return records
    }

    private func queryCount(db: OpaquePointer, sql: String) -> Int? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else {
            return nil
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }

        let value = sqlite3_column_int64(statement, 0)
        return Int(value)
    }
}
