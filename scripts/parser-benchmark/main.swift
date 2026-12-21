// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

struct Row: Decodable {
    let path: String
    let title: String
    let year: Int?
    let season: Int?
    let episodes: [Int]
    let airDate: String?
    let source: String
    let kind: String?
    // Provenance is required only for independently labeled real files.
    let sourceUrl: URL?
}

let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let decoder = JSONDecoder()
decoder.keyDecodingStrategy = .convertFromSnakeCase
let inputs = try decoder.decode([Row].self, from: data)
let gate = CommandLine.arguments.contains("--gate")
let sample = CommandLine.arguments.contains("--sample")

let observed = CommandLine.arguments.contains("--observed")
let grouping = observed && CommandLine.arguments.contains("--grouping")
let requiredCategories = ["movie": 100, "episode": 120, "recording": 50, "extra": 30]
if observed {
    var seenPaths = Set<String>()
    for row in inputs {
        let parts = row.path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              let filename = parts.last, filename.contains("."),
              !row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = row.sourceUrl, url.scheme == "https", url.host != nil,
              let kind = row.kind, requiredCategories[kind] != nil,
              seenPaths.insert(row.path.precomposedStringWithCanonicalMapping).inserted,
              kind != "episode" || !row.episodes.isEmpty || row.airDate != nil else {
            FileHandle.standardError.write(Data("Invalid or duplicate observed filename: \(row.path)\n".utf8))
            exit(2)
        }
    }
}

func norm(_ value: String) -> String {
    let words = value.precomposedStringWithCanonicalMapping.lowercased()
    return words.unicodeScalars.filter {
        CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
    }.map(String.init).joined()
}

func dateLabel(_ value: DateComponents?) -> String? {
    guard let year = value?.year, let month = value?.month, let day = value?.day else { return nil }
    return String(format: "%04d-%02d-%02d", year, month, day)
}

var correct = 0
var mismatches: [String: Int] = [:]
var grouped: [String: (passed: Int, total: Int)] = [:]
for row in inputs {
    let parts = row.path.split(separator: "/").map(String.init)
    guard let filename = parts.last else { continue }
    let folders = Array(parts.dropLast())
    let classification = LibraryLocalGrouping.classify(filename: filename, folders: folders)
    let got = classification.name
    if grouping {
        let expected = row.kind == "movie" ? "movie" : row.kind == "episode" ? "episode" : "other"
        let pass = classification.kind.rawValue == expected
            && (expected != "episode" || (norm(got.title) == norm(row.title)
                && got.season == row.season && got.episodes == row.episodes
                && dateLabel(got.airDate) == row.airDate))
        grouped[row.kind!, default: (0, 0)].total += 1
        if pass {
            grouped[row.kind!, default: (0, 0)].passed += 1
            correct += 1
        } else {
            print("\(row.path) | expected \(expected) / \(row.title), got \(classification.kind.rawValue) / \(got.title)")
        }
        continue
    }
    let fields: [(String, Bool)] = observed ? [
        ("title", norm(got.title) == norm(row.title)),
        ("year", got.year == row.year),
        ("season", got.season == row.season),
        ("episode", got.episodes == row.episodes),
        ("date", dateLabel(got.airDate) == row.airDate),
        ("extra", got.isExtra == (row.kind == "extra"))
    ] : [
        ("title", norm(got.title) == norm(row.title)),
        ("year", row.year == nil || got.year == row.year),
        ("season", sample ? got.season == row.season : row.season == nil || got.season == row.season),
        ("episode", sample ? got.episodes.first == row.episodes.first : row.episodes.isEmpty || got.episodes == row.episodes),
        ("date", sample || row.kind == "movie" || row.airDate == nil || dateLabel(got.airDate) == row.airDate),
        ("movie type", sample || row.kind != "movie" || (got.season == nil && got.episodes.isEmpty && got.airDate == nil))
    ]
    let pass = fields.allSatisfy { $0.1 }
    for (field, passed) in fields where !passed { mismatches[field, default: 0] += 1 }
    let group = observed ? row.kind! : row.source
    grouped[group, default: (0, 0)].total += 1
    if pass {
        correct += 1
        grouped[group, default: (0, 0)].passed += 1
    } else {
        print("\(row.path) | expected=\(row.title), \(row.year as Any), \(row.season as Any), \(row.episodes), \(row.airDate as Any) | got=\(got.title), \(got.year as Any), \(got.season as Any), \(got.episodes), \(dateLabel(got.airDate) as Any)")
    }
}
for (name, score) in grouped.sorted(by: { $0.key < $1.key }) {
    print("\(name): \(score.passed)/\(score.total)")
}
print("Mismatches by field: " + mismatches.sorted(by: { $0.key < $1.key })
    .map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
let percentage = inputs.isEmpty ? 0 : Double(correct) * 100 / Double(inputs.count)
print("RESULT \(correct)/\(inputs.count) (\(String(format: "%.2f", percentage))%)")
if gate && observed {
    let deficits = requiredCategories.sorted(by: { $0.key < $1.key }).compactMap { kind, minimum -> String? in
        let total = grouped[kind]?.total ?? 0
        return total < minimum ? "\(kind): \(total)/\(minimum)" : nil
    }
    if !deficits.isEmpty {
        FileHandle.standardError.write(Data(("Incomplete observed corpus: " + deficits.joined(separator: ", ") + ".\n").utf8))
        exit(1)
    }
}
if gate && (inputs.count < 300 || percentage < 95) {
    FileHandle.standardError.write(Data("\(grouping ? "Grouping" : "Filename") benchmark requires at least 300 cases and 95% accuracy.\n".utf8))
    exit(1)
}
