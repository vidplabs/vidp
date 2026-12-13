// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics

/// Each horizontal band shares one width budget, not one budget per corner.
enum HUDWidthPolicy {
    struct Item<ID: Hashable> {
        let id: ID
        let minimumWidth: CGFloat
        /// Smaller values disappear first. nil protects controls without a good fallback.
        let hideOrder: Int?
    }

    static func fit<ID>(
        _ items: [Item<ID>], within width: CGFloat, spacing: CGFloat
    ) -> Set<ID> {
        var visible = Set(items.map(\.id))
        var removable: [(index: Int, order: Int, id: ID)] = []
        for (index, item) in items.enumerated() {
            if let order = item.hideOrder { removable.append((index, order, item.id)) }
        }
        removable.sort { first, second in
            if first.order == second.order { return first.index < second.index }
            return first.order < second.order
        }
        for item in removable {
            guard widthUsed(items.filter { visible.contains($0.id) }, spacing: spacing) > width else {
                break
            }
            visible.remove(item.id)
        }
        return visible
    }

    static func widthUsed<ID>(_ items: [Item<ID>], spacing: CGFloat) -> CGFloat {
        items.reduce(0) { $0 + $1.minimumWidth } + CGFloat(max(0, items.count - 1)) * spacing
    }
}
