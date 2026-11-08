import CoreGraphics

indirect enum BSPNode: Equatable, Sendable {
    case leaf(WindowToken)
    case split(axis: SplitAxis, ratio: CGFloat, first: BSPNode, second: BSPNode)

    var windows: [WindowToken] {
        switch self {
        case let .leaf(window): [window]
        case let .split(_, _, first, second): first.windows + second.windows
        }
    }

    func swapping(_ firstWindow: WindowToken, _ secondWindow: WindowToken) -> BSPNode {
        switch self {
        case let .leaf(window):
            if window == firstWindow { return .leaf(secondWindow) }
            if window == secondWindow { return .leaf(firstWindow) }
            return self
        case let .split(axis, ratio, first, second):
            return .split(
                axis: axis,
                ratio: ratio,
                first: first.swapping(firstWindow, secondWindow),
                second: second.swapping(firstWindow, secondWindow)
            )
        }
    }

    func balanced() -> BSPNode {
        switch self {
        case .leaf: self
        case let .split(axis, _, first, second):
            .split(axis: axis, ratio: 0.5, first: first.balanced(), second: second.balanced())
        }
    }

    func resizing(window: WindowToken, axis wanted: SplitAxis, delta: CGFloat) -> (node: BSPNode, found: Bool) {
        switch self {
        case .leaf:
            return (self, false)
        case let .split(axis, ratio, first, second):
            if first.windows.contains(window) {
                let child = first.resizing(window: window, axis: wanted, delta: delta)
                if child.found {
                    return (.split(axis: axis, ratio: ratio, first: child.node, second: second), true)
                }
                if axis == wanted {
                    return (.split(axis: axis, ratio: (ratio + delta).clampedSplit, first: first, second: second), true)
                }
            } else if second.windows.contains(window) {
                let child = second.resizing(window: window, axis: wanted, delta: delta)
                if child.found {
                    return (.split(axis: axis, ratio: ratio, first: first, second: child.node), true)
                }
                if axis == wanted {
                    return (.split(axis: axis, ratio: (ratio - delta).clampedSplit, first: first, second: second), true)
                }
            }
            return (self, false)
        }
    }

    func minimumSize(innerGap: CGFloat, minimumSizes: [WindowToken: CGSize]) -> CGSize {
        switch self {
        case let .leaf(window):
            return minimumSizes[window] ?? CGSize(width: 1, height: 1)
        case let .split(axis, _, first, second):
            let firstSize = first.minimumSize(innerGap: innerGap, minimumSizes: minimumSizes)
            let secondSize = second.minimumSize(innerGap: innerGap, minimumSizes: minimumSizes)
            if axis == .horizontal {
                return CGSize(width: firstSize.width + max(0, innerGap) + secondSize.width,
                              height: max(firstSize.height, secondSize.height))
            } else {
                return CGSize(width: max(firstSize.width, secondSize.width),
                              height: firstSize.height + max(0, innerGap) + secondSize.height)
            }
        }
    }

    func frames(
        in rect: CGRect,
        innerGap: CGFloat,
        minimumSizes: [WindowToken: CGSize],
        into result: inout [WindowToken: CGRect]
    ) {
        switch self {
        case let .leaf(window):
            result[window] = rect.integral
        case let .split(axis, ratio, first, second):
            let gap = max(0, innerGap)
            let firstMinimum = first.minimumSize(innerGap: gap, minimumSizes: minimumSizes)
            let secondMinimum = second.minimumSize(innerGap: gap, minimumSizes: minimumSizes)
            if axis == .horizontal {
                let available = max(0, rect.width - gap)
                let widths = Self.constrainedLengths(
                    available * ratio,
                    available: available,
                    firstMinimum: firstMinimum.width,
                    secondMinimum: secondMinimum.width
                )
                first.frames(
                    in: CGRect(x: rect.minX, y: rect.minY, width: widths.first, height: rect.height),
                    innerGap: gap,
                    minimumSizes: minimumSizes,
                    into: &result
                )
                second.frames(
                    in: CGRect(x: rect.minX + widths.first + gap, y: rect.minY, width: widths.second, height: rect.height),
                    innerGap: gap,
                    minimumSizes: minimumSizes,
                    into: &result
                )
            } else {
                let available = max(0, rect.height - gap)
                let heights = Self.constrainedLengths(
                    available * ratio,
                    available: available,
                    firstMinimum: firstMinimum.height,
                    secondMinimum: secondMinimum.height
                )
                first.frames(
                    in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: heights.first),
                    innerGap: gap,
                    minimumSizes: minimumSizes,
                    into: &result
                )
                second.frames(
                    in: CGRect(x: rect.minX, y: rect.minY + heights.first + gap, width: rect.width, height: heights.second),
                    innerGap: gap,
                    minimumSizes: minimumSizes,
                    into: &result
                )
            }
        }
    }

    private static func constrainedLengths(
        _ preferred: CGFloat,
        available: CGFloat,
        firstMinimum: CGFloat,
        secondMinimum: CGFloat
    ) -> (first: CGFloat, second: CGFloat) {
        let first = max(1, firstMinimum)
        let second = max(1, secondMinimum)
        if first + second > available {
            let firstLength = floor(min(max(preferred, 1), max(1, available - 1)))
            return (firstLength, max(1, available - firstLength))
        }
        let firstLength = floor(min(max(preferred, first), available - second))
        return (firstLength, available - firstLength)
    }
}

/// A tree `reflowToFit` replaced because its windows did not fit, and the
/// tree it put in its place.
struct BSPReflow: Equatable, Sendable {
    let original: BSPNode
    let fitted: BSPNode
}

struct BSPLayout: Equatable, Sendable {
    private(set) var root: BSPNode?
    private(set) var focused: WindowToken?
    /// The tree before it was reflowed to fit. Minimums learned from an app
    /// that applied a resize late are forgotten again, so the tree returns
    /// once it fits, unless it changed since the reflow.
    private(set) var reflowed: BSPReflow?

    var windows: [WindowToken] { root?.windows ?? [] }

    /// Adds `window` to the grid. The tree is always `grid` of its windows,
    /// so the shape depends only on their count; the window splits the one
    /// tile that grid needs split, and every other window keeps its tile.
    mutating func insert(_ window: WindowToken) {
        var order = windows
        order.insert(window, at: Self.slot(joining: order.count))
        root = Self.grid(order[...])
        focused = window
    }

    /// Removes `window` and gives its tile to the window that joined last in
    /// grid order, so at most that one window moves.
    mutating func remove(_ window: WindowToken) {
        var order = windows
        guard let index = order.firstIndex(of: window) else { return }
        let last = Self.slot(joining: order.count - 1)
        let moved = order[last]
        order[index] = moved
        order.remove(at: last)
        root = order.isEmpty ? nil : Self.grid(order[...])
        guard focused == window else { return }
        // Focus the window that took the freed tile, or the one that grew.
        focused = moved != window ? moved : (last > 0 ? order[last - 1] : nil)
    }

    /// Halves the area evenly and alternately: side by side first, then each
    /// half top and bottom, then each quarter side by side again. Odd counts
    /// give the second half the extra window, so no tile ever spans both
    /// columns and up to eight windows sit in two rows.
    static func grid(_ windows: ArraySlice<WindowToken>, axis: SplitAxis = .horizontal) -> BSPNode {
        guard windows.count > 1 else { return .leaf(windows.first!) }
        let middle = windows.startIndex + windows.count / 2
        let next: SplitAxis = axis == .horizontal ? .vertical : .horizontal
        return .split(
            axis: axis,
            ratio: 0.5,
            first: grid(windows[..<middle], axis: next),
            second: grid(windows[middle...], axis: next)
        )
    }

    /// The index in the window order of `grid` with `count` windows at which
    /// one more window joins: right after the window whose tile it splits.
    static func slot(joining count: Int) -> Int {
        guard count > 1 else { return count }
        let half = count / 2
        return count.isMultiple(of: 2) ? half + slot(joining: count - half) : slot(joining: half)
    }

    mutating func focus(_ window: WindowToken) {
        if windows.contains(window) { focused = window }
    }

    mutating func focus(
        _ direction: Direction,
        in bounds: CGRect,
        gaps: LayoutGaps,
        minimumSizes: [WindowToken: CGSize] = [:]
    ) {
        guard let focused,
              let next = Geometry.nearest(
                from: focused,
                direction: direction,
                frames: frames(in: bounds, gaps: gaps, minimumSizes: minimumSizes)
              )
        else { return }
        self.focused = next
    }

    mutating func focusNext() {
        guard !windows.isEmpty else { return }
        let index = windows.firstIndex(of: focused!)!
        self.focused = windows[(index + 1) % windows.count]
    }

    mutating func move(
        _ direction: Direction,
        in bounds: CGRect,
        gaps: LayoutGaps,
        minimumSizes: [WindowToken: CGSize] = [:]
    ) {
        guard let focused,
              let target = Geometry.nearest(
                from: focused,
                direction: direction,
                frames: frames(in: bounds, gaps: gaps, minimumSizes: minimumSizes)
              )
        else { return }
        root = root?.swapping(focused, target)
    }

    mutating func swap(_ window: WindowToken, with target: WindowToken) {
        guard window != target, windows.contains(window), windows.contains(target) else { return }
        root = root?.swapping(window, target)
        focused = window
    }

    mutating func resize(axis: SplitAxis, delta: CGFloat) {
        guard let focused, let root else { return }
        self.root = root.resizing(window: focused, axis: axis, delta: delta).node
    }

    mutating func balance() { root = root?.balanced() }

    @discardableResult
    mutating func reflowToFit(
        in bounds: CGRect,
        gaps: LayoutGaps,
        minimumSizes: [WindowToken: CGSize]
    ) -> Bool {
        if let reflowed, reflowed.fitted != root { self.reflowed = nil }
        let order = windows
        guard order.count > 1, let root else { return false }
        guard !Self.fits(root, in: bounds, gaps: gaps, minimumSizes: minimumSizes) else {
            guard let reflowed, Self.fits(reflowed.original, in: bounds, gaps: gaps, minimumSizes: minimumSizes)
            else { return false }
            self.root = reflowed.original
            self.reflowed = nil
            return true
        }
        let original = reflowed?.original ?? root
        defer { if let fitted = self.root, fitted != root { reflowed = BSPReflow(original: original, fitted: fitted) } }

        let gap = max(0, gaps.inner)
        let usable = bounds.insetBy(dx: max(0, gaps.outer), dy: max(0, gaps.outer))
        for columnCount in Array(2...order.count) + [1] {
            let base = order.count / columnCount
            let extra = order.count % columnCount
            var index = 0
            var columns: [(node: BSPNode, width: CGFloat, height: CGFloat)] = []
            for column in 0..<columnCount {
                let count = base + (column < extra ? 1 : 0)
                let group = Array(order[index..<(index + count)])
                index += count
                let widths = group.map { max(1, minimumSizes[$0]?.width ?? 1) }
                let heights = group.map { max(1, minimumSizes[$0]?.height ?? 1) }
                columns.append((
                    Self.chain(group.map(BSPNode.leaf), lengths: heights, axis: .vertical, gap: gap),
                    widths.max()!,
                    heights.reduce(0, +) + gap * CGFloat(max(0, group.count - 1))
                ))
            }
            let neededWidth = columns.reduce(0) { $0 + $1.width }
                + gap * CGFloat(max(0, columns.count - 1))
            guard neededWidth <= usable.width + 4,
                  columns.map(\.height).max()! <= usable.height + 4
            else { continue }
            self.root = Self.chain(columns.map(\.node), lengths: columns.map(\.width), axis: .horizontal, gap: gap)
            return true
        }
        return false
    }

    private static func fits(
        _ node: BSPNode,
        in bounds: CGRect,
        gaps: LayoutGaps,
        minimumSizes: [WindowToken: CGSize]
    ) -> Bool {
        var frames: [WindowToken: CGRect] = [:]
        node.frames(
            in: bounds.insetBy(dx: max(0, gaps.outer), dy: max(0, gaps.outer)),
            innerGap: gaps.inner,
            minimumSizes: minimumSizes,
            into: &frames
        )
        return node.windows.allSatisfy { window in
            guard let frame = frames[window] else { return false }
            let minimum = minimumSizes[window] ?? CGSize(width: 1, height: 1)
            return frame.width + 4 >= minimum.width && frame.height + 4 >= minimum.height
        }
    }

    private static func chain(
        _ nodes: [BSPNode],
        lengths: [CGFloat],
        axis: SplitAxis,
        gap: CGFloat
    ) -> BSPNode {
        guard nodes.count > 1 else { return nodes[0] }
        var node = nodes.last!
        var remaining = lengths.last!
        for index in nodes.indices.dropLast().reversed() {
            let available = max(2, lengths[index] + remaining)
            node = .split(
                axis: axis,
                ratio: (lengths[index] / available).clampedSplit,
                first: nodes[index],
                second: node
            )
            remaining += gap + lengths[index]
        }
        return node
    }

    func frames(
        in bounds: CGRect,
        gaps: LayoutGaps,
        minimumSizes: [WindowToken: CGSize] = [:]
    ) -> [WindowToken: CGRect] {
        guard let root else { return [:] }
        let outer = max(0, gaps.outer)
        let usable = bounds.insetBy(dx: outer, dy: outer)
        var result: [WindowToken: CGRect] = [:]
        root.frames(in: usable, innerGap: gaps.inner, minimumSizes: minimumSizes, into: &result)
        return result
    }
}

private extension CGFloat {
    var clampedSplit: CGFloat { Swift.min(0.9, Swift.max(0.1, self)) }
}
