// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB

/// Owns a single Library database. The application can keep this service
/// separate from playback, and tests can use a temporary database.
actor LibraryService {
    let databaseURL: URL
    private let database: LibraryDatabase

    init(databaseURL: URL, migrator: DatabaseMigrator) throws {
        self.databaseURL = databaseURL
        database = try LibraryDatabase(url: databaseURL, migrator: migrator)
    }
}
