import AppKit

// Hit-testing tests for the tab bar in the app's window style. The window is never shown.

@MainActor
private final class TabBarFixture {
    let window: NSWindow
    private(set) var bar: TabBarView!
    private(set) var selected: [String] = []
    private(set) var closed: [String] = []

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

    /// Hit-tests like a click, then sends mouse-down to the view found.
    func mouseDown(at point: NSPoint, in view: NSView) {
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ) else { return }
        hitView(at: point, in: view)?.mouseDown(with: event)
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
                for point in points { fixture.mouseDown(at: point, in: pill) }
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

func tabBarViewTests() -> [(String, () -> Void)] {
    [
        ("clickSelectsTab", { MainActor.assumeIsolated { testClickSelectsTab() } }),
        ("closeButtonReceivesClick", { MainActor.assumeIsolated { testCloseButtonReceivesClick() } }),
    ]
}
