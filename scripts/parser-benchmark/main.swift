// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
struct Row: Decodable {
    let path: String
    let title: String
    let year: Int?
    let season: Int?
    let episode: Int?
}
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let inputs = try JSONDecoder().decode([Row].self, from: data)
func norm(_ value: String) -> String {
    value.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
}
var correct = 0
for row in inputs {
    let parts = row.path.split(separator: "/").map(String.init)
    let got = MediaNameParser.parse(filename: parts.last!, folders: Array(parts.dropLast()))
    if norm(got.title) == norm(row.title), row.year == nil || got.year == row.year,
       got.season == row.season, got.episodes.first == row.episode {
        correct += 1
    } else {
        print("\(row.path) | expected=\(row.title), \(row.year as Any), \(row.season as Any), \(row.episode as Any) | got=\(got.title), \(got.year as Any), \(got.season as Any), \(got.episodes)")
    }
}
print("RESULT \(correct)/\(inputs.count)")
