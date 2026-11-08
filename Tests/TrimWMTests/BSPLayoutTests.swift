import CoreGraphics
import XCTest
@testable import TrimWM

final class BSPLayoutTests: XCTestCase {
    private let wide = CGRect(x: 0, y: 0, width: 1000, height: 600)
    private let tall = CGRect(x: 0, y: 0, width: 400, height: 900)
    private let gaps = LayoutGaps()

    func testFirstWindowFillsBounds() {
        var layout = BSPLayout()
        layout.insert(token(1))
        XCTAssertEqual(layout.frames(in: wide, gaps: gaps)[token(1)], wide)
    }

    func testAutotilingSplitsWideRegionLeftRight() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))

        XCTAssertEqual(layout.frames(in: wide, gaps: gaps)[token(1)], CGRect(x: 0, y: 0, width: 500, height: 600))
        XCTAssertEqual(layout.frames(in: wide, gaps: gaps)[token(2)], CGRect(x: 500, y: 0, width: 500, height: 600))
    }

    func testSecondWindowOpensASecondColumnEvenInATallRegion() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))

        XCTAssertEqual(layout.frames(in: tall, gaps: gaps)[token(1)], CGRect(x: 0, y: 0, width: 200, height: 900))
        XCTAssertEqual(layout.frames(in: tall, gaps: gaps)[token(2)], CGRect(x: 200, y: 0, width: 200, height: 900))
    }

    func testGridHasTwoColumnsThenTwoRowsThenSplitsQuartersSideBySide() {
        let layout = grid(6)
        let frames = layout.frames(in: wide, gaps: gaps)
        // A B / C D E F, in the order the windows joined: 1 2 / 4 6 3 5.
        XCTAssertEqual(frames[token(1)], CGRect(x: 0, y: 0, width: 500, height: 300))
        XCTAssertEqual(frames[token(2)], CGRect(x: 500, y: 0, width: 500, height: 300))
        XCTAssertEqual(frames[token(4)], CGRect(x: 0, y: 300, width: 250, height: 300))
        XCTAssertEqual(frames[token(6)], CGRect(x: 250, y: 300, width: 250, height: 300))
        XCTAssertEqual(frames[token(3)], CGRect(x: 500, y: 300, width: 250, height: 300))
        XCTAssertEqual(frames[token(5)], CGRect(x: 750, y: 300, width: 250, height: 300))
    }

    func testThreeWindowsLeaveTheFirstAtFullHeight() {
        let frames = grid(3).frames(in: wide, gaps: gaps)
        XCTAssertEqual(frames[token(1)], CGRect(x: 0, y: 0, width: 500, height: 600))
        XCTAssertEqual(frames[token(2)], CGRect(x: 500, y: 0, width: 500, height: 300))
        XCTAssertEqual(frames[token(3)], CGRect(x: 500, y: 300, width: 500, height: 300))
    }

    func testNoTileSpansBothColumnsAndEightWindowsStayInTwoRows() {
        for count in 2...8 {
            let frames = grid(count).frames(in: wide, gaps: gaps)
            for frame in frames.values {
                XCTAssertLessThanOrEqual(frame.width, 500, "\(count) windows")
                XCTAssertGreaterThanOrEqual(frame.height, count > 2 ? 300 : 600, "\(count) windows")
            }
        }
    }

    func testShapeIgnoresFocus() {
        var focusedFirst = BSPLayout()
        for id in 1...4 {
            focusedFirst.focus(token(1))
            focusedFirst.insert(token(CGWindowID(id)))
        }
        XCTAssertEqual(focusedFirst.root, grid(4).root)
    }

    func testJoiningWindowMovesNoOtherWindow() {
        for count in 1...11 {
            var layout = grid(count)
            let before = layout.frames(in: wide, gaps: gaps)
            layout.insert(token(99))
            let after = layout.frames(in: wide, gaps: gaps)
            let moved = before.keys.filter { after[$0] != before[$0] }
            XCTAssertEqual(moved.count, 1, "\(count) windows")
            for window in moved { XCTAssertTrue(before[window]!.contains(after[window]!)) }
            XCTAssertEqual(layout.root, BSPLayout.grid(layout.windows[...]))
        }
    }

    func testClosingAnyWindowKeepsTheGridAndMovesAtMostOneWindow() {
        for count in 2...8 {
            for closed in 1...count {
                var layout = grid(count)
                let before = layout.frames(in: wide, gaps: gaps)
                layout.remove(token(CGWindowID(closed)))
                XCTAssertEqual(layout.root, BSPLayout.grid(layout.windows[...]))
                let after = layout.frames(in: wide, gaps: gaps)
                let relocated = after.keys.filter { !after[$0]!.contains(before[$0]!) }
                XCTAssertLessThanOrEqual(relocated.count, 1, "\(count) windows, closed \(closed)")
            }
        }
    }

    func testClosingTheLeftWindowNeverLeavesAFullWidthTile() {
        var layout = grid(3)
        layout.remove(token(1))
        layout.focus(token(2))
        layout.insert(token(4))

        let frames = layout.frames(in: wide, gaps: gaps)
        XCTAssertEqual(Set(frames.values.map(\.width)), [500])
    }

    func testRemovingFocusedWindowFocusesTheWindowThatTakesItsTile() {
        var layout = grid(3)
        layout.focus(token(1))
        layout.remove(token(1))
        XCTAssertEqual(layout.root, .split(axis: .horizontal, ratio: 0.5, first: .leaf(token(3)), second: .leaf(token(2))))
        XCTAssertEqual(layout.focused, token(3))

        layout = grid(3)
        layout.focus(token(3))
        layout.remove(token(3))
        XCTAssertEqual(layout.root, .split(axis: .horizontal, ratio: 0.5, first: .leaf(token(1)), second: .leaf(token(2))))
        XCTAssertEqual(layout.focused, token(2))
    }

    private func grid(_ count: Int) -> BSPLayout {
        var layout = BSPLayout()
        for id in 1...count { layout.insert(token(CGWindowID(id))) }
        return layout
    }

    func testResizePersistsAndBalanceResetsRatio() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        layout.focus(token(1))
        layout.resize(axis: .horizontal, delta: 0.1)
        XCTAssertEqual(layout.frames(in: wide, gaps: gaps)[token(1)]?.width, 600)
        layout.balance()
        XCTAssertEqual(layout.frames(in: wide, gaps: gaps)[token(1)]?.width, 500)
    }

    func testDirectionalFocusAndMoveUseVisibleGeometry() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        layout.focus(token(1))
        layout.focus(.right, in: wide, gaps: gaps)
        XCTAssertEqual(layout.focused, token(2))

        layout.move(.left, in: wide, gaps: gaps)
        XCTAssertEqual(layout.frames(in: wide, gaps: gaps)[token(2)]?.minX, 0)
    }

    func testFocusNextHandlesEmptySequentialAndWrappedFocus() {
        var layout = BSPLayout()
        layout.focusNext()
        XCTAssertNil(layout.focused)

        layout.insert(token(1))
        layout.insert(token(2))
        layout.focus(token(1))
        layout.focusNext()
        XCTAssertEqual(layout.focused, token(2))
        layout.focusNext()
        XCTAssertEqual(layout.focused, token(1))
    }

    func testResizeFindsFocusedWindowInsideSecondNestedBranch() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        layout.insert(token(3))
        layout.focus(token(3))

        layout.resize(axis: .vertical, delta: 0.1)

        let frames = layout.frames(in: wide, gaps: gaps)
        XCTAssertEqual(frames[token(2)]?.height, 240)
        XCTAssertEqual(frames[token(3)]?.height, 360)
    }

    func testResizeFindsFocusedWindowInsideFirstNestedBranch() {
        var layout = grid(4)
        layout.focus(token(4))

        layout.resize(axis: .vertical, delta: 0.1)

        let frames = layout.frames(in: wide, gaps: gaps)
        XCTAssertEqual(frames[token(1)]?.height, 240)
        XCTAssertEqual(frames[token(4)]?.height, 360)
    }

    func testMouseSwapExchangesWindowSlotsWithoutChangingTree() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        layout.insert(token(3))
        let before = layout.frames(in: wide, gaps: gaps)

        layout.swap(token(1), with: token(3))

        let after = layout.frames(in: wide, gaps: gaps)
        XCTAssertEqual(after[token(1)], before[token(3)])
        XCTAssertEqual(after[token(3)], before[token(1)])
        XCTAssertEqual(after[token(2)], before[token(2)])
        XCTAssertEqual(layout.focused, token(1))
    }

    func testInnerAndOuterGapsAreAppliedOnce() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        let frames = layout.frames(in: wide, gaps: .init(inner: 10, outer: 20))
        XCTAssertEqual(frames[token(1)], CGRect(x: 20, y: 20, width: 475, height: 560))
        XCTAssertEqual(frames[token(2)], CGRect(x: 505, y: 20, width: 475, height: 560))
    }

    func testMinimumSizesClampNestedSplitWithoutOverlap() {
        let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        layout.insert(token(3))

        let frames = layout.frames(
            in: square,
            gaps: gaps,
            minimumSizes: [
                token(2): CGSize(width: 1, height: 100),
                token(3): CGSize(width: 1, height: 600),
            ]
        )
        XCTAssertEqual(frames[token(1)], CGRect(x: 0, y: 0, width: 500, height: 1000))
        XCTAssertEqual(frames[token(2)], CGRect(x: 500, y: 0, width: 500, height: 400))
        XCTAssertEqual(frames[token(3)], CGRect(x: 500, y: 400, width: 500, height: 600))
        XCTAssertEqual(frames[token(2)]?.maxY, frames[token(3)]?.minY)
    }

    func testImpossibleMinimumsNeverProduceFramesOutsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 500)
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        let frames = layout.frames(
            in: bounds,
            gaps: gaps,
            minimumSizes: [
                token(1): CGSize(width: 300, height: 1),
                token(2): CGSize(width: 200, height: 1),
            ]
        )

        XCTAssertEqual(frames[token(1)], CGRect(x: 0, y: 0, width: 200, height: 500))
        XCTAssertEqual(frames[token(2)], CGRect(x: 200, y: 0, width: 200, height: 500))
        XCTAssertEqual(frames[token(1)]?.maxX, frames[token(2)]?.minX)
        XCTAssertEqual(frames.values.reduce(CGRect.null) { $0.union($1) }, bounds)
    }

    func testReflowsOnlyAnImpossibleConstrainedTreeIntoNonOverlappingColumns() {
        let windows = (1...5).map { token(CGWindowID($0)) }
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 972)
        let minimums = [
            windows[0]: CGSize(width: 1, height: 1),
            windows[1]: CGSize(width: 574, height: 1),
            windows[2]: CGSize(width: 740, height: 486),
            windows[3]: CGSize(width: 600, height: 400),
            windows[4]: CGSize(width: 715, height: 252),
        ]
        var layout = BSPLayout()
        for window in windows {
            layout.insert(window)
        }

        XCTAssertTrue(layout.reflowToFit(in: bounds, gaps: gaps, minimumSizes: minimums))
        let frames = layout.frames(in: bounds, gaps: gaps, minimumSizes: minimums)
        for window in windows {
            XCTAssertGreaterThanOrEqual(frames[window]!.width + 4, minimums[window]!.width)
            XCTAssertGreaterThanOrEqual(frames[window]!.height + 4, minimums[window]!.height)
        }
        for first in windows.indices {
            for second in windows.indices where second > first {
                let intersection = frames[windows[first]]!.intersection(frames[windows[second]]!)
                XCTAssertTrue(intersection.isNull || intersection.width == 0 || intersection.height == 0)
            }
        }
    }

    func testReflowUsesDefaultMinimumsForUnspecifiedWindows() {
        let windows = (1...5).map { token(CGWindowID($0)) }
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 972)
        var layout = BSPLayout()
        for window in windows {
            layout.insert(window)
        }
        let minimums = [
            windows[1]: CGSize(width: 574, height: 1),
            windows[2]: CGSize(width: 740, height: 486),
            windows[3]: CGSize(width: 600, height: 400),
            windows[4]: CGSize(width: 715, height: 252),
        ]

        XCTAssertTrue(layout.reflowToFit(
            in: bounds,
            gaps: gaps,
            minimumSizes: minimums
        ))
    }

    func testReflowedTreeReturnsOnceItsWindowsFitAgain() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        let sideBySide = layout.root
        // Like a late applied resize: an old width is taken for a minimum.
        let mistaken = [token(1): CGSize(width: 700, height: 1), token(2): CGSize(width: 400, height: 1)]

        XCTAssertTrue(layout.reflowToFit(in: wide, gaps: gaps, minimumSizes: mistaken))
        XCTAssertNotEqual(layout.root, sideBySide)
        XCTAssertFalse(layout.reflowToFit(in: wide, gaps: gaps, minimumSizes: mistaken))

        XCTAssertTrue(layout.reflowToFit(in: wide, gaps: gaps, minimumSizes: [token(2): CGSize(width: 400, height: 1)]))
        XCTAssertEqual(layout.root, sideBySide)
        XCTAssertNil(layout.reflowed)
    }

    func testReflowedTreeStaysOnceItChanged() {
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        XCTAssertTrue(layout.reflowToFit(
            in: wide,
            gaps: gaps,
            minimumSizes: [token(1): CGSize(width: 700, height: 1), token(2): CGSize(width: 400, height: 1)]
        ))
        layout.insert(token(3))
        let changed = layout.root

        XCTAssertFalse(layout.reflowToFit(in: wide, gaps: gaps, minimumSizes: [:]))
        XCTAssertEqual(layout.root, changed)
        XCTAssertNil(layout.reflowed)
    }

    func testReflowReturnsFalseWhenNoArrangementCanMeetMinimums() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 500)
        var layout = BSPLayout()
        layout.insert(token(1))
        layout.insert(token(2))
        let impossible = [
            token(1): CGSize(width: 600, height: 600),
            token(2): CGSize(width: 600, height: 600),
        ]

        XCTAssertFalse(layout.reflowToFit(
            in: bounds,
            gaps: gaps,
            minimumSizes: impossible
        ))
    }
}

private func token(_ id: CGWindowID) -> WindowToken { WindowToken(pid: 42, id: id) }
