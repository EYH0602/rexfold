import AppKit

// Drag to reorder tabs: press tracking, drop indicator, and survival across `reload`.

/// A tab under a held mouse button. Refers to the tab by key because `reload` rebuilds the pills.
struct TabPress {
    let tabKey: String
    var isDragging = false
    /// Latest pointer position, in window coordinates.
    var location: NSPoint
}

extension TabBarView {
    private static let dragThreshold: CGFloat = 4
    private static let indicatorSize = NSSize(width: 2, height: 18)

    private var pills: [TabPillView] { tabsStack.arrangedSubviews.compactMap { $0 as? TabPillView } }

    func setupDropIndicator() {
        dropIndicator.wantsLayer = true
        dropIndicator.layer?.backgroundColor = Theme.stateWorking.cgColor
        dropIndicator.layer?.cornerRadius = Self.indicatorSize.width / 2
        dropIndicator.isHidden = true
        clipDoc.addSubview(dropIndicator)
    }

    /// Follows the mouse from press to release: a click selects the tab, a drag moves it.
    ///
    /// Pulls events from the window itself, because a live backend event can rebuild the pressed pill
    /// and AppKit stops delivering drags to a view that has left the window.
    func trackPress(on tabKey: String, from event: NSEvent) {
        guard let window else { return }
        let start = event.locationInWindow
        press = TabPress(tabKey: tabKey, location: start)

        var lastDrag = event
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if next.type != .periodic { press?.location = next.locationInWindow }
            if next.type == .leftMouseUp { break }
            if next.type == .leftMouseDragged { lastDrag = next }
            guard let location = press?.location else { continue } // tab is gone: ignore the rest of this drag

            if press?.isDragging == false {
                guard hypot(location.x - start.x, location.y - start.y) > Self.dragThreshold else { continue }
                press?.isDragging = true
                // Keeps scrolling an overflowing bar while the pointer rests past its edge.
                NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.05)
            }
            clipDoc.autoscroll(with: lastDrag)
            refreshDrag()
        }

        guard let press else { return }
        let target = dropTarget(for: press)
        endPress()
        if !press.isDragging {
            callbacks.onSelectTab(tabKey)
        } else if let target {
            callbacks.onMoveTab(tabKey, target.beforeKey)
        }
    }

    /// Redraws the drag cue on the current pills, or cancels the press if its tab is gone.
    func refreshDrag() {
        guard let press else { return }
        guard let pill = pills.first(where: { $0.tabKey == press.tabKey }) else {
            endPress()
            return
        }
        guard press.isDragging else { return }
        pill.isDragged = true
        guard let target = dropTarget(for: press) else {
            dropIndicator.isHidden = true
            return
        }
        let size = Self.indicatorSize
        dropIndicator.frame = NSRect(
            x: max(0, target.x - size.width / 2), y: clipDoc.bounds.midY - size.height / 2,
            width: size.width, height: size.height
        )
        dropIndicator.isHidden = false
    }

    private func endPress() {
        if press?.isDragging == true { NSEvent.stopPeriodicEvents() }
        press = nil
        dropIndicator.isHidden = true
        pills.forEach { $0.isDragged = false }
    }

    /// The gap under the pointer, or nil when dropping there would leave the tab where it is.
    private func dropTarget(for press: TabPress) -> (beforeKey: String?, x: CGFloat)? {
        layoutSubtreeIfNeeded()
        let pills = pills
        guard let current = pills.firstIndex(where: { $0.tabKey == press.tabKey }) else { return nil }
        let x = tabsStack.convert(press.location, from: nil).x
        let gap = pills.firstIndex { x < $0.frame.midX } ?? pills.count
        guard gap != current, gap != current + 1 else { return nil }

        let half = tabsStack.spacing / 2
        let edge = gap < pills.count ? pills[gap].frame.minX - half : pills[gap - 1].frame.maxX + half
        return (gap < pills.count ? pills[gap].tabKey : nil, tabsStack.convert(NSPoint(x: edge, y: 0), to: clipDoc).x)
    }
}
