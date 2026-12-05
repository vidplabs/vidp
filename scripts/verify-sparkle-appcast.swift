// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation

let arguments = CommandLine.arguments
let namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
guard arguments.count == 7 else { exit(EXIT_FAILURE) }

let appcast = URL(fileURLWithPath: arguments[1])
let archive = URL(fileURLWithPath: arguments[2])
let expectedURL = arguments[3]
let version = arguments[4]
let plist = URL(fileURLWithPath: arguments[5])
let expectedFeedURL = arguments[6]

guard let plistData = try? Data(contentsOf: plist),
      let settings = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
      settings["SUFeedURL"] as? String == expectedFeedURL,
      settings["CFBundleVersion"] as? String == version,
      settings["CFBundleShortVersionString"] as? String == version,
      settings["SUVerifyUpdateBeforeExtraction"] as? Bool == true,
      let rawKey = settings["SUPublicEDKey"] as? String,
      let keyData = Data(base64Encoded: rawKey),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      let xml = try? XMLDocument(contentsOf: appcast, options: [.nodeLoadExternalEntitiesNever]),
      let items = try? xml.nodes(forXPath: "/rss/channel/item"),
      items.count == 1,
      let item = items.first as? XMLElement,
      item.elements(forLocalName: "version", uri: namespace).first?.stringValue == version,
      let minimum = settings["LSMinimumSystemVersion"] as? String,
      item.elements(forLocalName: "minimumSystemVersion", uri: namespace).count == 1,
      item.elements(forLocalName: "minimumSystemVersion", uri: namespace).first?.stringValue == minimum,
      item.elements(forName: "enclosure").count == 1,
      let enclosure = item.elements(forName: "enclosure").first,
      enclosure.attribute(forName: "url")?.stringValue == expectedURL,
      let length = enclosure.attribute(forName: "length")?.stringValue.flatMap(Int.init),
      let encodedSignature = enclosure.attribute(forLocalName: "edSignature", uri: namespace)?.stringValue,
      let signature = Data(base64Encoded: encodedSignature),
      let data = try? Data(contentsOf: archive, options: .mappedIfSafe),
      data.count == length,
      publicKey.isValidSignature(signature, for: data)
else {
    fputs("Appcast does not describe a validly signed copy of the verified release archive.\n", stderr)
    exit(EXIT_FAILURE)
}
