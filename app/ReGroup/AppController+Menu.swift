import AppKit

// Main menu, keyboard shortcuts, and tab cycling.

extension ReGroupAppDelegate {
    // MARK: - Main Menu & Keyboard Shortcuts

    func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About ReGroup", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit ReGroup (Detach Only)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File / Workspace menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "Session")
        let newTab = NSMenuItem(title: "New Tab…", action: #selector(menuNewTab), keyEquivalent: "t")
        newTab.target = self
        fileMenu.addItem(newTab)

        let splitRight = NSMenuItem(title: "Split Pane Right", action: #selector(menuSplitRight), keyEquivalent: "d")
        splitRight.target = self
        fileMenu.addItem(splitRight)

        let splitDown = NSMenuItem(title: "Split Pane Down", action: #selector(menuSplitDown), keyEquivalent: "D")
        splitDown.keyEquivalentModifierMask = [.command, .shift]
        splitDown.target = self
        fileMenu.addItem(splitDown)

        fileMenu.addItem(.separator())
        let quickSwitch = NSMenuItem(title: "Quick Switcher…", action: #selector(menuQuickSwitcher), keyEquivalent: "k")
        quickSwitch.target = self
        fileMenu.addItem(quickSwitch)

        let refresh = NSMenuItem(title: "Refresh Backends", action: #selector(menuRefresh), keyEquivalent: "r")
        refresh.target = self
        fileMenu.addItem(refresh)

        fileMenu.addItem(.separator())
        let closePane = NSMenuItem(title: "Close Pane / Tab…", action: #selector(menuCloseActive), keyEquivalent: "w")
        closePane.target = self
        fileMenu.addItem(closePane)

        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu (Copy / Paste)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(GhosttyTerminalView.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(GhosttyTerminalView.paste(_:)), keyEquivalent: "v")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Tab cycling
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let prevTab = NSMenuItem(title: "Previous Tab", action: #selector(menuPrevTab), keyEquivalent: "[")
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        prevTab.target = self
        viewMenu.addItem(prevTab)
        let nextTab = NSMenuItem(title: "Next Tab", action: #selector(menuNextTab), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        nextTab.target = self
        viewMenu.addItem(nextTab)
        let clearFilter = NSMenuItem(title: "Clear Work Root Filter", action: #selector(menuClearFilter), keyEquivalent: "\u{1b}")
        clearFilter.keyEquivalentModifierMask = []
        viewMenu.addItem(clearFilter)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Menu Selectors

    @objc private func menuNewTab() { handleNewTabShortcut() }
    @objc private func menuSplitRight() { splitActivePane(axis: .horizontal) }
    @objc private func menuSplitDown() { splitActivePane(axis: .vertical) }
    @objc private func menuQuickSwitcher() { showQuickSwitcher() }
    @objc private func menuRefresh() { setupClients(); refreshAllEndpoints() }
    @objc private func menuCloseActive() { requestCloseActivePaneOrTab() }
    @objc private func menuClearFilter() { clearWorkRootFilter() }
    @objc private func menuPrevTab() { cycleTab(delta: -1) }
    @objc private func menuNextTab() { cycleTab(delta: 1) }

    private func cycleTab(delta: Int) {
        guard let pid = selectedProjectID,
              let all = tabsByProject[pid], !all.isEmpty else { return }
        let visible = filteredWorkRootID.map { fid in all.filter { $0.workRootID == fid } } ?? all
        guard !visible.isEmpty else { return }
        let curIdx = visible.firstIndex(where: { $0.id == activeTabKeyByProject[pid] }) ?? 0
        let nextIdx = (curIdx + delta + visible.count) % visible.count
        selectTab(visible[nextIdx].id)
    }
}
