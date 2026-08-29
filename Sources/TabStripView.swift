import SwiftUI

/// The session tab strip: one chip per tab (title + close), a new-tab
/// button, and Cmd+T/Cmd+W shortcuts. Closing a connected tab asks for
/// confirmation; unconnected tabs close silently.
struct TabStripView: View {
    @Bindable var manager: SessionManager

    @State private var pendingClose: TerminalTabModel?
    @State private var showSettings = false
    @AppStorage("showsAgentPanel") private var showsAgentPanel = true
    @AppStorage("agentPanelEnabled") private var agentPanelEnabled = true

    var body: some View {
        HStack(spacing: 0) {
            // Toggle for the agent panel on the left; absent entirely when
            // the feature is switched off in Settings.
            if agentPanelEnabled {
                Button {
                    showsAgentPanel.toggle()
                } label: {
                    Image(systemName: "sidebar.leading")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .padding(.leading, 4)
            }
            chipStrip
            // Pane splitting for the active tab's focused pane; hidden
            // until there is a connected pane to split, capped when
            // further panes would be unreadably small.
            if manager.canSplitActiveTab {
                Button {
                    manager.splitActiveTab(axis: .horizontal)
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                }
                Button {
                    manager.splitActiveTab(axis: .vertical)
                } label: {
                    Image(systemName: "rectangle.split.1x2")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                }
            }
            // Settings, reachable while a terminal is open (font size
            // applies live to the session behind the sheet). Pinned
            // outside the scroll area so it never scrolls away.
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .padding(.trailing, 4)
        }
        .frame(height: 42)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        // Hardware Cmd+T/Cmd+W/Cmd+D; the buttons themselves are
        // invisible chrome. Cmd+T opens the new-connection editor (a
        // shortcut can't summon the + menu); Cmd+D / Cmd+Shift+D split
        // the focused pane like the strip's split buttons.
        .background {
            Button("") { requestClose(manager.activeTab) }
                .keyboardShortcut("w", modifiers: .command)
                .opacity(0)
            Button("") { manager.sessionForNewConnection().wantsNewConnectionSheet = true }
                .keyboardShortcut("t", modifiers: .command)
                .opacity(0)
            Button("") { manager.splitActiveTab(axis: .horizontal) }
                .keyboardShortcut("d", modifiers: .command)
                .opacity(0)
            Button("") { manager.splitActiveTab(axis: .vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .opacity(0)
            // Close the focused pane (no-op on a single-pane tab — that
            // is Cmd+W's job). Confirms via the pane's own dialog.
            Button("") {
                guard let tab = manager.activeTab,
                      let focused = tab.focusedSession else { return }
                tab.requestClosePane(focused)
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .opacity(0)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(isSheet: true)
        }
    }

    private var chipStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(manager.chipTabs) { tab in
                    chip(for: tab)
                }
                // The + rides directly after the last chip (browser
                // style) and is itself tab-shaped. It opens a session:
                // pick a saved connection (connects immediately) or
                // create a new one. It reuses an idle home tab rather
                // than stacking an empty tab.
                Menu {
                    let connections = ConnectionStore().list()
                    ForEach(connections) { connection in
                        Button(connection.displayName) {
                            ConnectionLauncher.connect(
                                connection, in: manager.sessionForNewConnection())
                        }
                    }
                    if !connections.isEmpty {
                        Divider()
                    }
                    Button("New Connection…") {
                        manager.sessionForNewConnection().wantsNewConnectionSheet = true
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            Color(uiColor: .secondarySystemFill),
                            in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private func chip(for tab: TerminalTabModel) -> some View {
        let isActive = manager.activeTabID == tab.id
        return HStack(spacing: 4) {
            // Red = a pane rang the bell in the background (agent wants
            // the user), green = connected and quiet.
            if tab.needsAttention {
                Circle()
                    .fill(.red)
                    .frame(width: 6, height: 6)
            } else if tab.isConnected {
                Circle()
                    .fill(.green)
                    .frame(width: 6, height: 6)
            }
            Text(tab.title.isEmpty ? String(localized: "New Tab") : tab.title)
                .font(.footnote.weight(isActive ? .semibold : .regular))
                .lineLimit(1)
            Button {
                requestClose(tab)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
            // The dialog is attached to the × button itself so the iPad
            // popover anchors at the tapped spot (attached to the strip
            // container, the anchor is ambiguous and the popover pops out
            // of the screen center). Per-tab binding: only the chip whose
            // close is pending presents it — Cmd+W anchors at the active
            // tab's ×.
            .confirmationDialog(
                "Disconnect and close this tab?",
                isPresented: Binding(
                    get: { pendingClose?.id == tab.id },
                    set: { if !$0 { pendingClose = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Close Tab", role: .destructive) {
                    manager.close(tab)
                    pendingClose = nil
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isActive ? AnyShapeStyle(Color.sanzuAccent.opacity(0.16)) : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture {
            manager.activeTabID = tab.id
        }
    }

    private func requestClose(_ tab: TerminalTabModel?) {
        guard let tab else { return }
        if tab.isConnected {
            pendingClose = tab
        } else {
            manager.close(tab)
        }
    }
}
