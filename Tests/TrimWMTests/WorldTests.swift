import CoreGraphics
import XCTest
@testable import TrimWM

final class WorldTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
    private let gaps = LayoutGaps()

    func testWorkspacesKeepIndependentWindowSets() {
        var world = World()
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.add(token(2), to: 2, bounds: bounds, gaps: gaps)
        XCTAssertEqual(Set(world.visibleFrames(bounds: bounds, gaps: gaps).keys), [token(1)])
        world.switchWorkspace(to: 2)
        XCTAssertEqual(Set(world.visibleFrames(bounds: bounds, gaps: gaps).keys), [token(2)])
    }

    func testStatusListsOccupiedWorkspacesAndVisibleEmptyWorkspace() {
        var world = World(workspaceCount: 5)
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.add(token(2), to: 2, bounds: bounds, gaps: gaps)
        world.add(token(3), to: 5, bounds: bounds, gaps: gaps)
        world.setFullscreen(token(1), enabled: true)
        XCTAssertEqual(world.statusText, "[1NF] 2T 5T")

        world.switchWorkspace(to: 3)
        XCTAssertEqual(world.statusText, "1NF 2T [3T] 5T")
    }

    func testMoveToWorkspaceCanFollowOrStay() {
        var world = World()
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.move(token(1), to: 3, follow: false, currentFrame: bounds, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleWorkspace, 1)
        XCTAssertEqual(world.workspace(of: token(1)), 3)
        world.move(token(1), to: 4, follow: true, currentFrame: bounds, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleWorkspace, 4)
    }

    func testMoveToWorkspaceNoOpsStillHonorValidFollowTarget() {
        var world = World(workspaceCount: 3)
        world.move(
            token(99),
            to: 2,
            follow: true,
            currentFrame: bounds,
            bounds: bounds,
            gaps: gaps
        )
        XCTAssertEqual(world.visibleWorkspace, 2)

        world.add(token(1), to: 2, bounds: bounds, gaps: gaps)
        world.move(
            token(1),
            to: 2,
            follow: true,
            currentFrame: bounds,
            bounds: bounds,
            gaps: gaps
        )
        XCTAssertEqual(world.workspace(of: token(1)), 2)

        world.move(
            token(1),
            to: 99,
            follow: false,
            currentFrame: bounds,
            bounds: bounds,
            gaps: gaps
        )
        XCTAssertEqual(world.workspace(of: token(1)), 2)
    }

    func testMoveCommandPrefersNativeFocusFromFrontmostAppAcrossWorkspaces() {
        var world = World(workspaceCount: 3)
        let visible = WindowToken(pid: 7, id: 1)
        let activeHidden = WindowToken(pid: 8, id: 2)
        let live = WindowToken(pid: 8, id: 3)
        world.add(visible, to: 1, bounds: bounds, gaps: gaps)
        world.add(activeHidden, to: 2, bounds: bounds, gaps: gaps)
        world.add(live, to: 2, bounds: bounds, gaps: gaps)

        XCTAssertEqual(
            CommandTargetResolver.resolve(
                liveFocused: live,
                frontmostPID: 8,
                nativelyFocused: [visible, activeHidden],
                world: world
            ),
            live
        )
        XCTAssertEqual(
            CommandTargetResolver.resolve(
                frontmostPID: 9,
                nativelyFocused: [activeHidden],
                world: world
            ),
            visible
        )
    }

    func testFloatingTogglePreservesFrameAndReturnsToLayout() {
        var workspace = WorkspaceState()
        workspace.add(token(1), floating: nil, bounds: bounds, gaps: gaps)
        let frame = CGRect(x: 100, y: 100, width: 300, height: 200)
        workspace.toggleFloating(token(1), currentFrame: frame, bounds: bounds, gaps: gaps)
        XCTAssertEqual(workspace.floating[token(1)], frame)
        XCTAssertTrue(workspace.layout.windows.isEmpty)
        workspace.toggleFloating(token(1), currentFrame: frame, bounds: bounds, gaps: gaps)
        XCTAssertNil(workspace.floating[token(1)])
        XCTAssertEqual(workspace.layout.windows, [token(1)])
    }

    func testLayoutConversionPreservesCanonicalOrderAndFloatingWindows() {
        var workspace = WorkspaceState()
        workspace.add(token(1), floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(token(2), floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(token(3), floating: CGRect(x: 1, y: 2, width: 3, height: 4), bounds: bounds, gaps: gaps)
        workspace.changeLayout(to: .niri, bounds: bounds, gaps: gaps)
        XCTAssertEqual(workspace.layout.windows, [token(1), token(2)])
        XCTAssertNotNil(workspace.floating[token(3)])
        workspace.changeLayout(to: .autotile, bounds: bounds, gaps: gaps)
        XCTAssertEqual(workspace.layout.windows, [token(1), token(2)])
    }

    func testFullscreenExclusivelyShowsFocusedWindowInNiri() {
        var workspace = WorkspaceState()
        workspace.add(token(1), floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(token(2), floating: nil, bounds: bounds, gaps: gaps)
        workspace.changeLayout(to: .niri, bounds: bounds, gaps: gaps)
        let tiled = workspace.frames(bounds: bounds, gaps: gaps)
        workspace.fullscreen = token(1)
        XCTAssertEqual(workspace.frames(bounds: bounds, gaps: gaps), [token(1): bounds])
        workspace.fullscreen = nil
        XCTAssertEqual(workspace.frames(bounds: bounds, gaps: gaps), tiled)
    }

    func testFullscreenKeepsSameApplicationFloatingOverlaysVisible() {
        var workspace = WorkspaceState()
        let fullscreen = WindowToken(pid: 7, id: 1)
        let overlay = WindowToken(pid: 7, id: 2)
        let sameApplicationTiledWindow = WindowToken(pid: 7, id: 3)
        let unrelated = WindowToken(pid: 8, id: 4)
        let overlayFrame = CGRect(x: 200, y: 150, width: 300, height: 240)
        workspace.add(fullscreen, floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(sameApplicationTiledWindow, floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(overlay, floating: overlayFrame, bounds: bounds, gaps: gaps)
        workspace.add(
            unrelated,
            floating: CGRect(x: 50, y: 50, width: 200, height: 200),
            bounds: bounds,
            gaps: gaps
        )

        workspace.fullscreen = fullscreen

        XCTAssertEqual(workspace.frames(bounds: bounds, gaps: gaps), [
            fullscreen: bounds,
            overlay: overlayFrame,
        ])
    }

    func testFocusingObscuredWindowLeavesFullscreenInBothLayouts() {
        for mode in [LayoutMode.autotile, .niri] {
            var workspace = WorkspaceState()
            let fullscreen = WindowToken(pid: 7, id: 1)
            let otherApplication = WindowToken(pid: 8, id: 2)
            workspace.add(fullscreen, floating: nil, bounds: bounds, gaps: gaps)
            workspace.add(otherApplication, floating: nil, bounds: bounds, gaps: gaps)
            workspace.changeLayout(to: mode, bounds: bounds, gaps: gaps)
            workspace.fullscreen = fullscreen

            workspace.setFocus(otherApplication, bounds: bounds, gaps: gaps)

            XCTAssertNil(workspace.fullscreen)
            XCTAssertEqual(workspace.focused, otherApplication)
            XCTAssertEqual(
                Set(workspace.frames(bounds: bounds, gaps: gaps).keys),
                [fullscreen, otherApplication]
            )
        }
    }

    func testFocusingSameApplicationOverlayKeepsFullscreen() {
        var workspace = WorkspaceState()
        let fullscreen = WindowToken(pid: 7, id: 1)
        let overlay = WindowToken(pid: 7, id: 2)
        workspace.add(fullscreen, floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(
            overlay,
            floating: CGRect(x: 100, y: 100, width: 300, height: 200),
            bounds: bounds,
            gaps: gaps
        )
        workspace.fullscreen = fullscreen

        workspace.setFocus(overlay, bounds: bounds, gaps: gaps)

        XCTAssertEqual(workspace.fullscreen, fullscreen)
        XCTAssertEqual(workspace.focused, overlay)
    }

    func testLeavingFullscreenRestoresTiledAndFloatingWindowFrames() {
        var workspace = WorkspaceState()
        let fullscreen = WindowToken(pid: 7, id: 1)
        let tiled = WindowToken(pid: 8, id: 2)
        let overlay = WindowToken(pid: 7, id: 3)
        workspace.add(fullscreen, floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(tiled, floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(
            overlay,
            floating: CGRect(x: 200, y: 150, width: 300, height: 240),
            bounds: bounds,
            gaps: gaps
        )
        let normalFrames = workspace.frames(bounds: bounds, gaps: gaps)

        workspace.fullscreen = fullscreen
        workspace.fullscreen = nil

        XCTAssertEqual(workspace.frames(bounds: bounds, gaps: gaps), normalFrames)
    }

    func testStaleFullscreenWindowFallsBackToNormalLayout() {
        var workspace = WorkspaceState()
        workspace.add(token(1), floating: nil, bounds: bounds, gaps: gaps)
        workspace.add(
            token(2),
            floating: CGRect(x: 100, y: 100, width: 300, height: 200),
            bounds: bounds,
            gaps: gaps
        )
        let normalFrames = workspace.frames(bounds: bounds, gaps: gaps)

        workspace.fullscreen = token(99)

        XCTAssertEqual(workspace.frames(bounds: bounds, gaps: gaps), normalFrames)
    }

    func testDirectionalFocusMoveAndResizeIncludeFloatingWindows() {
        var world = World(workspaceCount: 1)
        world.add(token(1), to: 1, bounds: bounds, gaps: .init())
        world.add(token(2), to: 1, floating: CGRect(x: 700, y: 100, width: 200, height: 200), bounds: bounds, gaps: .init())
        world.focus(token(1), bounds: bounds, gaps: .init())
        world.focus(.right, bounds: bounds, gaps: .init())
        XCTAssertEqual(world.visible.focused, token(2))
        world.moveFocused(.left, bounds: bounds, gaps: .init())
        world.resizeFocused(.right, pixels: 50, bounds: bounds)
        XCTAssertEqual(world.visible.floating[token(2)], CGRect(x: 650, y: 100, width: 250, height: 200))
    }

    func testNiriInsertionAndLayoutConversionRevealFocusedColumn() {
        var workspace = WorkspaceState()
        for id in 1...3 { workspace.add(token(CGWindowID(id)), floating: nil, bounds: bounds, gaps: gaps) }
        workspace.changeLayout(to: .niri, bounds: bounds, gaps: gaps)
        XCTAssertTrue(workspace.frames(bounds: bounds, gaps: gaps)[token(3)]!.intersects(bounds))

        workspace.add(token(4), floating: nil, bounds: bounds, gaps: gaps)
        XCTAssertEqual(workspace.focused, token(4))
        XCTAssertTrue(workspace.frames(bounds: bounds, gaps: gaps)[token(4)]!.intersects(bounds))
    }

    func testNiriConsumeExpelAndWidthKeepFocusedColumnVisible() {
        var world = World(workspaceCount: 1)
        for id in 1...4 { world.add(token(CGWindowID(id)), to: 1, bounds: bounds, gaps: gaps) }
        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.consume(.left, bounds: bounds, gaps: gaps)
        world.expel(.right, bounds: bounds, gaps: gaps)
        world.setColumnWidth(1, bounds: bounds, gaps: gaps)
        XCTAssertTrue(world.visibleFrames(bounds: bounds, gaps: gaps)[token(4)]!.intersects(bounds))
    }

    func testNiriVerticalResizeChangesFocusedStackRow() {
        var world = World(workspaceCount: 1)
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.add(token(2), to: 1, bounds: bounds, gaps: gaps)
        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.consume(.left, bounds: bounds, gaps: gaps)
        let before = world.visibleFrames(bounds: bounds, gaps: gaps)[token(2)]!
        world.resizeFocused(.up, pixels: -60, bounds: bounds)
        let after = world.visibleFrames(bounds: bounds, gaps: gaps)
        XCTAssertLessThan(after[token(2)]!.height, before.height)
        XCTAssertEqual(after[token(1)]!.maxY, after[token(2)]!.minY)
    }

    func testEveryNiriFocusEntryPointRevealsTheFocusedColumn() {
        var world = World(workspaceCount: 1)
        for id in 1...4 { world.add(token(CGWindowID(id)), to: 1, bounds: bounds, gaps: gaps) }
        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)

        world.focus(token(1), bounds: bounds, gaps: gaps)
        XCTAssertTrue(world.visibleFrames(bounds: bounds, gaps: gaps)[token(1)]!.intersects(bounds))

        let next = world.visible.layout.windows[1]
        world.focusNext(bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visible.focused, next)
        XCTAssertTrue(world.visibleFrames(bounds: bounds, gaps: gaps)[next]!.intersects(bounds))

        world.focusIfVisible(token(4), bounds: bounds, gaps: gaps)
        XCTAssertTrue(world.visibleFrames(bounds: bounds, gaps: gaps)[token(4)]!.intersects(bounds))
    }

    func testNiriDirectionalFocusUsesColumnsAndRowsRatherThanGlobalGeometry() {
        var world = World(workspaceCount: 1)
        for id in 1...3 { world.add(token(CGWindowID(id)), to: 1, bounds: bounds, gaps: gaps) }
        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.focus(token(2), bounds: bounds, gaps: gaps)
        world.consume(.left, bounds: bounds, gaps: gaps)
        world.focus(token(3), bounds: bounds, gaps: gaps)

        world.focus(.up, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visible.focused, token(3))

        world.focus(.left, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visible.focused, token(1))
        world.focus(.down, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visible.focused, token(2))
    }

    func testRepeatedOrFloatingFocusDoesNotCancelNiriCentering() {
        var world = World(workspaceCount: 1)
        for id in 1...3 { world.add(token(CGWindowID(id)), to: 1, bounds: bounds, gaps: gaps) }
        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.focus(token(1), bounds: bounds, gaps: gaps)
        world.centerColumn(bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleFrames(bounds: bounds, gaps: gaps)[token(1)]?.midX, bounds.midX)

        world.focusIfVisible(token(1), bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleFrames(bounds: bounds, gaps: gaps)[token(1)]?.midX, bounds.midX)

        world.add(
            token(4),
            to: 1,
            floating: CGRect(x: 100, y: 100, width: 200, height: 200),
            bounds: bounds,
            gaps: gaps
        )
        world.focusIfVisible(token(4), bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleFrames(bounds: bounds, gaps: gaps)[token(1)]?.midX, bounds.midX)
    }

    func testFocusNextWrapsAndFocusIfVisibleNeverChangesWorkspace() {
        var world = World(workspaceCount: 2)
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.add(token(2), to: 1, bounds: bounds, gaps: gaps)
        world.add(token(3), to: 2, bounds: bounds, gaps: gaps)
        world.focus(token(1), bounds: bounds, gaps: gaps)
        world.focusNext(bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visible.focused, token(2))
        world.focusNext(bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visible.focused, token(1))
        world.focusIfVisible(token(3), bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleWorkspace, 1)
        XCTAssertEqual(world.visible.focused, token(1))
    }

    func testNativeApplicationFocusSwitchesToWindowsWorkspace() {
        var world = World(workspaceCount: 3)
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.add(token(2), to: 3, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleWorkspace, 1)

        world.focus(token(2), bounds: bounds, gaps: gaps)

        XCTAssertEqual(world.visibleWorkspace, 3)
        XCTAssertEqual(world.visible.focused, token(2))
        XCTAssertEqual(Set(world.visibleFrames(bounds: bounds, gaps: gaps).keys), [token(2)])
    }

    func testTiledCommandsCoverBothLayoutsAndRemoval() {
        var world = World(workspaceCount: 1)
        for id in 1...3 { world.add(token(CGWindowID(id)), to: 1, bounds: bounds, gaps: gaps) }
        let before = world.visibleFrames(bounds: bounds, gaps: gaps)
        world.focus(token(1), bounds: bounds, gaps: gaps)
        world.moveFocused(.right, bounds: bounds, gaps: gaps)
        world.resizeFocused(.right, pixels: 100, bounds: bounds)
        world.balanceVisible()
        XCTAssertNotEqual(world.visibleFrames(bounds: bounds, gaps: gaps), before)

        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.focus(.right, bounds: bounds, gaps: gaps)
        world.moveFocused(.left, bounds: bounds, gaps: gaps)
        world.resizeFocused(.right, pixels: 100, bounds: bounds)
        world.centerColumn(bounds: bounds, gaps: gaps)
        world.remove(token(2))
        XCTAssertNil(world.workspace(of: token(2)))
        XCTAssertEqual(Set(world.visible.windows), [token(1), token(3)])
    }

    func testMouseMoveRejectsMissingWindowsAndSwapsBothLayoutModes() {
        var world = World(workspaceCount: 1)
        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.add(token(2), to: 1, bounds: bounds, gaps: gaps)
        let initial = world.visibleFrames(bounds: bounds, gaps: gaps)

        world.moveTiledItem(
            containing: token(99),
            to: token(1),
            bounds: bounds,
            gaps: gaps
        )
        world.moveTiledItem(
            containing: token(1),
            to: token(99),
            bounds: bounds,
            gaps: gaps
        )
        XCTAssertEqual(world.visibleFrames(bounds: bounds, gaps: gaps), initial)

        world.moveTiledItem(
            containing: token(1),
            to: token(2),
            bounds: bounds,
            gaps: gaps
        )
        XCTAssertEqual(world.visibleFrames(bounds: bounds, gaps: gaps)[token(1)], initial[token(2)])

        world.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        world.moveTiledItem(
            containing: token(1),
            to: token(2),
            bounds: bounds,
            gaps: gaps
        )
        XCTAssertEqual(world.visible.focused, token(1))
        XCTAssertEqual(world.visible.layout.windows, [token(1), token(2)])
    }

    func testWorldReflowCoversNoOpWrongLayoutAndSuccessfulRebuild() {
        var empty = World(workspaceCount: 1)
        empty.reflowVisibleToFit(bounds: bounds, gaps: gaps, minimumSizes: [:])
        XCTAssertTrue(empty.visible.windows.isEmpty)

        empty.changeVisibleLayout(to: .niri, bounds: bounds, gaps: gaps)
        empty.reflowVisibleToFit(bounds: bounds, gaps: gaps, minimumSizes: [:])
        XCTAssertEqual(empty.visible.layout.mode, .niri)

        let windows = (1...5).map { token(CGWindowID($0)) }
        let largeBounds = CGRect(x: 0, y: 0, width: 1920, height: 972)
        var world = World(workspaceCount: 1)
        for window in windows {
            world.add(window, to: 1, bounds: largeBounds, gaps: gaps)
        }
        let minimums = [
            windows[0]: CGSize(width: 1, height: 1),
            windows[1]: CGSize(width: 574, height: 1),
            windows[2]: CGSize(width: 740, height: 486),
            windows[3]: CGSize(width: 600, height: 400),
            windows[4]: CGSize(width: 715, height: 252),
        ]

        world.reflowVisibleToFit(
            bounds: largeBounds,
            gaps: gaps,
            minimumSizes: minimums
        )

        let frames = world.visibleFrames(
            bounds: largeBounds,
            gaps: gaps,
            minimumSizes: minimums
        )
        for window in windows {
            XCTAssertGreaterThanOrEqual(frames[window]!.width + 4, minimums[window]!.width)
            XCTAssertGreaterThanOrEqual(frames[window]!.height + 4, minimums[window]!.height)
        }
    }

    func testNoOpCommandsAndFullscreenCleanupAreSafe() {
        var world = World(workspaceCount: 1)
        world.switchWorkspace(to: 99)
        world.focusNext(bounds: bounds, gaps: gaps)
        world.balanceVisible()
        world.consume(.left, bounds: bounds, gaps: gaps)
        world.expel(.right, bounds: bounds, gaps: gaps)
        world.centerColumn(bounds: bounds, gaps: gaps)
        world.setColumnWidth(0.5, bounds: bounds, gaps: gaps)
        XCTAssertEqual(world.visibleWorkspace, 1)

        world.add(token(1), to: 1, bounds: bounds, gaps: gaps)
        world.setFullscreen(token(1), enabled: true)
        world.remove(token(1))
        XCTAssertNil(world.visible.fullscreen)
    }

    /// Random operations never lose a window or focus one that is not in view.
    func testRandomOperationsKeepWindowsAndFocusConsistent() {
        struct R: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) } }
        let b = CGRect(x: 0, y: 25, width: 2560, height: 1409), g = LayoutGaps(inner: 1, outer: 1)
        let dirs: [Direction] = [.left, .right, .up, .down]
        var problems: [String: Int] = [:]
        for seed in 0..<100 as Range<UInt64> {
            var r = R(s: seed); var w = World(); var known: Set<WindowToken> = []
            for _ in 0..<200 {
                let t = WindowToken(pid: Int32.random(in: 1...4, using: &r), id: UInt32.random(in: 1...12, using: &r))
                let d = dirs.randomElement(using: &r)!
                let f = CGRect(x: 100, y: 100, width: 500, height: 400)
                let operation = Int.random(in: 0..<16, using: &r)
                switch operation {
                case 0...3: if !known.contains(t) { w.add(t, to: Int.random(in: 1...3, using: &r), floating: Bool.random(using: &r) && Bool.random(using: &r) ? f : nil, bounds: b, gaps: g); known.insert(t) }
                case 4: w.remove(t); known.remove(t)
                case 5: w.focus(t, bounds: b, gaps: g)
                case 6: w.focus(d, bounds: b, gaps: g)
                case 7: w.focusNext(bounds: b, gaps: g)
                case 8: w.moveFocused(d, bounds: b, gaps: g)
                case 9: w.changeVisibleLayout(to: [.autotile, .niri, .tabs].randomElement(using: &r)!, bounds: b, gaps: g)
                case 10: if known.contains(t) { w.toggleFloating(t, frame: f, bounds: b, gaps: g) }
                case 11: if w.workspace(of: t) == w.visibleWorkspace { w.focusIfVisible(t, bounds: b, gaps: g); w.setFullscreen(t, enabled: Bool.random(using: &r)) }
                case 12: w.consume(d, bounds: b, gaps: g); w.expel(d, bounds: b, gaps: g)
                case 13: w.move(t, to: Int.random(in: 1...3, using: &r), follow: Bool.random(using: &r), currentFrame: f, bounds: b, gaps: g)
                case 14: w.switchWorkspace(to: Int.random(in: 1...3, using: &r))
                default: w.resizeFocused(d, pixels: 60, bounds: b); w.reflowVisibleToFit(bounds: b, gaps: g, minimumSizes: [:])
                }
                let all = w.workspaces.flatMap(\.windows)
                if Set(all) != known || all.count != known.count { problems["lost/duplicate", default: 0] += 1 }
                for s in w.workspaces {
                    if (s.focused == nil) != s.windows.isEmpty { problems["focus nil mismatch", default: 0] += 1 }
                    if let x = s.focused, !s.windows.contains(x) { problems["focus foreign", default: 0] += 1 }
                }
                if let x = w.visible.focused, let fr = w.visibleFrames(bounds: b, gaps: g)[x] { if !fr.intersects(b) { problems["focused off screen", default: 0] += 1 } }
                else if w.visible.focused != nil { problems["focus not in view after \(operation)", default: 0] += 1 }
            }
        }
        XCTAssertEqual(problems, [:])
    }
}

private func token(_ id: CGWindowID) -> WindowToken { WindowToken(pid: 7, id: id) }
