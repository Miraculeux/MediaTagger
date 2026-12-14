import SwiftUI
import AppKit

private struct FindAlbumInfoKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var findAlbumInfo: (() -> Void)? {
        get { self[FindAlbumInfoKey.self] }
        set { self[FindAlbumInfoKey.self] = newValue }
    }
}

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @State private var folderOpenError: String?
    @State private var showAlbumLookup = false

    /// Default startup split: sidebar 1/5, detail 3/10, file list takes the
    /// remainder (1/2). Captured once at view creation so user resizes are
    /// not overridden on every redraw.
    private let columnWidths: (sidebar: CGFloat, content: CGFloat, detail: CGFloat) = {
        let screenWidth = NSScreen.main?.visibleFrame.width ?? 1600
        let sidebar = screenWidth / 5           // 2/10
        let detail  = screenWidth * 3 / 10      // 3/10
        let content = screenWidth - sidebar - detail   // 5/10
        return (sidebar, content, detail)
    }()

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 180, ideal: columnWidths.sidebar)
        } content: {
            FileListView()
                .navigationSplitViewColumnWidth(min: 280, ideal: columnWidths.content)
        } detail: {
            DetailPane()
                .navigationSplitViewColumnWidth(min: 320, ideal: columnWidths.detail)
        }
        .navigationTitle(appState.rootURL?.lastPathComponent ?? "Media Tagger")
        .onOpenURL { url in
            do {
                try appState.openExternalFolder(url) {
                    let alert = NSAlert()
                    alert.messageText = "Leave the batch editor?"
                    alert.informativeText = "Opening another folder will discard unapplied batch settings."
                    alert.addButton(withTitle: "Cancel")
                    alert.addButton(withTitle: "Open Folder")
                    return alert.runModal() == .alertSecondButtonReturn
                }
            } catch {
                folderOpenError = error.localizedDescription
            }
        }
        .alert("Could not open folder", isPresented: Binding(
            get: { folderOpenError != nil },
            set: { if !$0 { folderOpenError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(folderOpenError ?? "")
        }
        // Floating progress + cancel button over the whole window so
        // long-running batches (auto-repair covers, batch tag edit) can be
        // interrupted from anywhere, not just the editor that launched them.
        .overlay(alignment: .bottom) {
            BatchProgressOverlay()
                .animation(.easeInOut(duration: 0.15), value: appState.batchInProgress)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Find Album Info…", action: openAlbumLookup)
                .disabled(!appState.canLookUpAlbum)
                .help("Find album tags and artwork for the current folder. Finish pending edits first.")
            }
            ToolbarItem(placement: .navigation) {
                Button {
                    appState.pickRootFolder()
                } label: {
                    Label("Choose Root", systemImage: "folder.badge.plus")
                }
                .disabled(appState.albumLookupActive)
            }
            ToolbarItem(placement: .navigation) {
                Button {
                    appState.refreshFiles()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh file list (⌘R)")
                .keyboardShortcut("r", modifiers: .command)
                .disabled(appState.selectedFolder == nil && appState.rootURL == nil)
            }
        }
        .focusedSceneValue(\.findAlbumInfo, appState.canLookUpAlbum ? openAlbumLookup : nil)
        .sheet(isPresented: $showAlbumLookup, onDismiss: { appState.albumLookupActive = false }) {
            if let folder = appState.selectedFolder {
                AlbumLookupView(folder: folder).environmentObject(appState)
            }
        }
    }

    private func openAlbumLookup() {
        guard appState.canLookUpAlbum else { return }
        appState.albumLookupActive = true
        showAlbumLookup = true
    }
}
