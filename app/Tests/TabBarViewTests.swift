import AppKit

// Click and drag tests for the tab bar in the app's window style. The window is never shown.

@MainActor
private final class TabBarFixture {
    let window: NSWindow
    private(set) var bar: TabBarView!
    private(set) var selected: [String] = []
    private(set) var closed: [String] = []
    private(set) var moves: [String] = []

    init(titles: [String], activeIndex: Int, filterAlias: String?) {
        // Same style as ReGroupAppDelegate.buildWindow: the tab bar sits under the transparent titlebar.
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false

        bar = TabBarView(callbacks: .init(
            onSelectTab: { [weak self] key in self?.selected.append(key) },
            onCloseTabRequested: { [weak self] key in self?.closed.append(key) },
            onMoveTab: { [weak self] key, target in self?.moves.append("\(key) before \(target ?? "end")") },
            onNewTab: {},
            onClearFilter: {}
        ))
        bar.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 200),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        window.contentView = root

        reload(titles, activeIndex: activeIndex, filterAlias: filterAlias)
    }

    func reload(_ titles: [String], activeIndex: Int = 0, filterAlias: String? = nil) {
        let tabs = titles.map(Self.tab)
        bar.reload(
            tabs: tabs,
            activeTabKey: tabs[activeIndex].id,
            filterAlias: filterAlias,
            connectivityByEndpoint: [EndpointID(rawValue: "ep"): .online]
        )
        window.layoutIfNeeded()
    }

    static func tab(_ title: String) -> TabRecord {
        func ref(pane: String?) -> RemoteRef {
            RemoteRef(endpointID: EndpointID(rawValue: "ep"), backendKind: .herdr, sessionID: "w",
                      tabID: "t\(title)", paneID: pane, terminalID: nil)
        }
        let pane = PaneRecord(ref: ref(pane: "p\(title)"), title: "zsh", foregroundProcess: nil, cwd: nil,
                              agentName: nil, activity: .unknown, ownership: .unknown)
        return TabRecord(ref: ref(pane: nil), workRootID: WorkRootID(rawValue: "wr"),
                         projectID: ProjectID(rawValue: "prj"), hostAlias: "mac", title: title,
                         isCustomTitle: false, panes: [pane], layout: .leaf(paneKey: pane.id),
                         isReadOnlyOffline: false)
    }

    /// The tab view for `title`, found by its tooltip.
    func pill(_ title: String) -> NSView? {
        Self.descendants(of: bar).first { $0.toolTip == "mac · \(title)" }
    }

    static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    /// The view the window would send a click to at `point` (in `view` coordinates).
    func hitView(at point: NSPoint, in view: NSView) -> NSView? {
        let inWindow = view.convert(point, to: nil)
        return window.contentView?.superview?.hitTest(inWindow)
    }

    /// Hit-tests like a click and presses the view found. The drags and the release are queued first,
    /// because a tab pulls them from the event queue while it handles mouse-down.
    /// `whileHeld` runs with the button still down, after the drags.
    func press(at point: NSPoint, in view: NSView, dragBy steps: [CGFloat] = [], whileHeld: (() -> Void)? = nil) {
        let start = view.convert(point, to: nil)
        func event(_ type: NSEvent.EventType, _ dx: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: start.x + dx, y: start.y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )!
        }
        for dx in steps { NSApplication.shared.postEvent(event(.leftMouseDragged, dx), atStart: false) }
        let release = event(.leftMouseUp, steps.last ?? 0)
        if let whileHeld {
            let end = NSPoint(x: start.x + (steps.last ?? 0), y: start.y)
            let deadline = Date().addingTimeInterval(2)
            func runOnceDragged() {
                guard bar.press?.location == end || Date() > deadline else {
                    DispatchQueue.main.async { runOnceDragged() }
                    return
                }
                whileHeld()
                NSApplication.shared.postEvent(release, atStart: false)
            }
            DispatchQueue.main.async { runOnceDragged() }
        } else {
            NSApplication.shared.postEvent(release, atStart: false)
        }
        hitView(at: point, in: view)?.mouseDown(with: event(.leftMouseDown, 0))
    }

    /// Drags the middle of `title` to the given fraction of `target`'s width.
    func drag(_ title: String, to target: String, at fraction: CGFloat, whileHeld: (() -> Void)? = nil) {
        guard let from = pill(title), let to = pill(target) else {
            expect(false, "tab view not found")
            return
        }
        let dx = to.frame.minX + to.frame.width * fraction - from.frame.midX
        press(at: NSPoint(x: from.bounds.midX, y: from.bounds.midY), in: from,
              dragBy: [dx / 2, dx], whileHeld: whileHeld)
    }
}

@MainActor
private func testClickSelectsTab() {
    let titles = ["1", "2", "3"]
    for filterAlias in [nil, "mac"] {
        for activeIndex in titles.indices {
            for title in titles {
                let fixture = TabBarFixture(titles: titles, activeIndex: activeIndex, filterAlias: filterAlias)
                let context = "filter=\(filterAlias ?? "none") active=\(titles[activeIndex]) click=\(title)"
                guard let pill = fixture.pill(title) else {
                    expect(false, "\(context): tab view not found")
                    continue
                }
                let b = pill.bounds
                let points = [
                    NSPoint(x: 13, y: b.midY),              // label
                    NSPoint(x: b.maxX - 30, y: b.midY),     // empty part
                    NSPoint(x: b.midX, y: b.minY + 2),      // edges
                    NSPoint(x: b.midX, y: b.maxY - 2),
                ]
                for point in points { fixture.press(at: point, in: pill) }
                expectEqual(fixture.selected, points.map { _ in TabBarFixture.tab(title).id }, context)
            }
        }
    }
}

@MainActor
private func testCloseButtonReceivesClick() {
    let fixture = TabBarFixture(titles: ["1", "2"], activeIndex: 1, filterAlias: "mac")
    guard let pill = fixture.pill("1"),
          let close = TabBarFixture.descendants(of: pill).compactMap({ $0 as? NSButton }).first else {
        expect(false, "close button not found")
        return
    }
    close.isHidden = false // shown on hover
    fixture.window.layoutIfNeeded()
    let hit = fixture.hitView(at: NSPoint(x: close.bounds.midX, y: close.bounds.midY), in: close)
    expect(hit === close, "click on × hits \(hit.map { "\(type(of: $0))" } ?? "nothing")")
    close.performClick(nil)
    expectEqual(fixture.closed, [TabBarFixture.tab("1").id], "close callback")
    expectEqual(fixture.selected, [], "× must not select the tab")
}

@MainActor
private func testDragReportsDropPosition() {
    func key(_ title: String) -> String { TabBarFixture.tab(title).id }
    let fixture = TabBarFixture(titles: ["1", "2", "3"], activeIndex: 0, filterAlias: nil)
    fixture.drag("3", to: "1", at: 0.2)
    fixture.drag("1", to: "3", at: 0.2)
    fixture.drag("1", to: "3", at: 0.8)
    expectEqual(fixture.moves, ["\(key("3")) before \(key("1"))", "\(key("1")) before \(key("3"))",
                                "\(key("1")) before end"], "drops")
    fixture.drag("2", to: "1", at: 0.8)
    fixture.drag("2", to: "3", at: 0.2)
    expectEqual(fixture.moves.count, 3, "dropping next to its own place reports nothing")
    expectEqual(fixture.selected, [], "a drag does not select")
}

@MainActor
private func testSmallMovementIsAClick() {
    let fixture = TabBarFixture(titles: ["1", "2"], activeIndex: 0, filterAlias: nil)
    guard let pill = fixture.pill("2") else { return expect(false, "tab view not found") }
    fixture.press(at: NSPoint(x: pill.bounds.midX, y: pill.bounds.midY), in: pill, dragBy: [3])
    expectEqual(fixture.selected, [TabBarFixture.tab("2").id], "3 pt is below the threshold")
}

@MainActor
private func testReloadDuringDrag() {
    let fixture = TabBarFixture(titles: ["1", "2", "3"], activeIndex: 0, filterAlias: nil)
    let bar = fixture.bar!
    fixture.drag("3", to: "1", at: 0.2) {
        fixture.reload(["1", "2", "3", "4"])
        expect(!bar.dropIndicator.isHidden, "cue survives a reload")
    }
    expectEqual(fixture.moves.count, 1, "drag survives a reload")
    fixture.drag("3", to: "1", at: 0.2) {
        fixture.reload(["1", "2"])
        expect(bar.dropIndicator.isHidden, "cue goes away with the tab")
    }
    expectEqual(fixture.moves.count, 1, "a closed tab is not moved")
    expectEqual(fixture.selected, [], "nor selected")
    expect(bar.press == nil && bar.dropIndicator.isHidden, "no drag state left behind")
}

func tabBarViewTests() -> [(String, () -> Void)] {
    [
        ("clickSelectsTab", { MainActor.assumeIsolated { testClickSelectsTab() } }),
        ("closeButtonReceivesClick", { MainActor.assumeIsolated { testCloseButtonReceivesClick() } }),
        ("dragReportsDropPosition", { MainActor.assumeIsolated { testDragReportsDropPosition() } }),
        ("smallMovementIsAClick", { MainActor.assumeIsolated { testSmallMovementIsAClick() } }),
        ("reloadDuringDrag", { MainActor.assumeIsolated { testReloadDuringDrag() } }),
    ]
}
