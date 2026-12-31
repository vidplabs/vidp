// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import XCTest
@testable import VidpLibrary

final class LibrarySearchTests: XCTestCase {
    private func fixture() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try LibrarySchema.migrator.migrate(queue)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO library_folder(id, bookmark, last_known_path, display_name, added_at)
                    VALUES (1, x'00', '/synthetic', 'External Movies', 0);
                INSERT INTO item(id, kind, title, original_title) VALUES
                    (1, 'movie', 'Alpha Movie', 'Original Title'),
                    (2, 'movie', 'Blue River', NULL),
                    (3, 'movie', 'Ghost Index', NULL);
                INSERT INTO media_file(id, folder_id, item_id, rel_path, state, added_at) VALUES
                    (10, 1, 1, 'Alpha.1080p.x264.mkv', 'present', 0),
                    (11, 1, 1, 'Alpha.720p.Survivor.mkv', 'offline', 0),
                    (12, 1, 2, 'Blue.x265.mkv', 'present', 0),
                    (13, 1, 3, 'Ghost.mkv', 'present', 0),
                    (14, 1, NULL, 'Unclassified.mov', 'present', 0);
                INSERT INTO credit(owner_type, owner_id, name, role) VALUES ('item', 1, 'Jane Example', 'cast');
                """)
            try LibrarySchema.rebuildSearchIndex(in: db)
        }
        return queue
    }

    func testLiteralSearchAndExactLinkedMediaIDs() throws {
        let queue = try fixture()
        try queue.read { db in
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Alpha", in: db), [10, 11])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "lpha", in: db), [10, 11])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "1080p", in: db), [10])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "survivor", in: db), [11])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "x", in: db), [13]) // The real title Ghost Index contains x.
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Original Title", in: db), [10, 11])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Jane Example", in: db), [10, 11])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "External Movies", in: db), [10, 11, 12, 13, 14])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Unclass", in: db), [14])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "  ", in: db), [])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "\"", in: db), [])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Alpha OR Blue", in: db), [])
        }
    }

    func testStaleIndexAndVisibilityCannotCreateGhostResults() throws {
        let queue = try fixture()
        // Deliberately leave the FTS index stale, including an orphaned posting.
        try queue.write { db in
            try db.execute(sql: """
                DELETE FROM media_file WHERE id = 10;
                DELETE FROM media_file WHERE id = 13;
                DELETE FROM item WHERE id = 3;
                UPDATE item SET original_title = 'Corrected' WHERE id = 1;
                DELETE FROM credit WHERE owner_id = 1;
                UPDATE media_file SET user_ignored = 1 WHERE id = 12;
                """)
        }
        try queue.read { db in
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Ghost", in: db), [])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "1080p", in: db), [])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Survivor", in: db), [11])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Original Title", in: db), [])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Jane Example", in: db), [])
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Blue", in: db), [])
        }
    }

    func testTenThousandMediaLookup() throws {
        let queue = try fixture()
        try queue.write { db in
            for i in 100...10099 {
                try db.execute(sql: "INSERT INTO item(id, kind, title) VALUES (?, 'movie', ?)", arguments: [i, "Synthetic Movie \(i)"])
                try db.execute(sql: """
                    INSERT INTO media_file(id, folder_id, item_id, rel_path, state, added_at)
                    VALUES (?, 1, ?, ?, 'present', 0)
                    """, arguments: [i, i, "Synthetic.Movie.\(i).mkv"])
            }
            try LibrarySchema.rebuildSearchIndex(in: db)
        }
        try queue.read { db in
            XCTAssertEqual(try LibrarySearchStore.mediaIDs(matching: "Synthetic Movie 9876", in: db), [9876])
        }
        measure {
            let matches = try? queue.read { db in
                try LibrarySearchStore.mediaIDs(matching: "Synthetic Movie 9876", in: db)
            }
            XCTAssertEqual(matches, [9876])
        }
    }
}
