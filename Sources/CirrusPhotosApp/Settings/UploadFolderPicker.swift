import Observation
import PhotoCache
import SwiftUI
import SynologyAPI

/// The folders of one space, read level by level as they are expanded.
@MainActor
@Observable
final class FolderTreeModel {
    struct Row: Identifiable, Equatable {
        let folder: FolderSummary
        let depth: Int
        var id: Int64 { folder.id }
    }

    let space: PhotoSpace
    private(set) var root: FolderSummary?
    private(set) var children: [Int64: [FolderSummary]] = [:]
    private(set) var expanded: Set<Int64> = []
    private(set) var loading: Set<Int64> = []
    private(set) var error: String?
    @ObservationIgnored private let repository: CachedPhotosRepository

    init(space: PhotoSpace, repository: CachedPhotosRepository) {
        self.space = space
        self.repository = repository
    }

    /// The folders shown, parents before their children.
    var rows: [Row] {
        var rows: [Row] = []
        func add(_ folder: FolderSummary, depth: Int) {
            rows.append(Row(folder: folder, depth: depth))
            guard expanded.contains(folder.id) else { return }
            for child in children[folder.id] ?? [] { add(child, depth: depth + 1) }
        }
        if let root { add(root, depth: 0) }
        return rows
    }

    /// Whether the folder can be expanded: it has subfolders, or they have not been read.
    func canExpand(_ id: Int64) -> Bool { children[id]?.isEmpty != true }

    func folder(_ id: Int64) -> FolderSummary? {
        root?.id == id ? root : children.values.lazy.joined().first { $0.id == id }
    }

    /// Reads the top level and opens the folders above `path`. Returns the folder at `path`.
    func open(revealing path: String?) async -> Int64? {
        await load(0)
        guard var current = root else { return nil }
        expanded.insert(current.id)
        guard let path else { return nil }
        if current.name == path { return current.id }
        while let next = children[current.id]?.first(where: { path == $0.name || path.hasPrefix($0.name + "/") }) {
            if next.name == path { return next.id }
            await expand(next.id)
            current = next
        }
        return nil
    }

    func expand(_ id: Int64) async {
        expanded.insert(id)
        await load(id)
    }

    func collapse(_ id: Int64) { expanded.remove(id) }

    /// `id` 0 is the space's top folder.
    private func load(_ id: Int64) async {
        guard loading.insert(id).inserted else { return }
        defer { loading.remove(id) }
        error = nil
        for await event in await repository.folderDirectory(id: id, space: space) {
            guard !Task.isCancelled else { return }
            switch event {
            case .value(let directory, _):
                if id == 0 { root = directory.folder }
                children[directory.folder.id] = directory.children
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }
}

/// Chooses a NAS folder in one space from a tree.
struct UploadFolderPicker: View {
    let current: UploadFolder?
    let onChoose: (UploadFolder) -> Void
    @State private var tree: FolderTreeModel
    @State private var selection: Int64?
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    init(space: PhotoSpace, repository: CachedPhotosRepository, current: UploadFolder?, onChoose: @escaping (UploadFolder) -> Void) {
        self.current = current
        self.onChoose = onChoose
        _tree = State(initialValue: FolderTreeModel(space: space, repository: repository))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tree.space == .personal ? "Upload Folder for Personal Library" : "Upload Folder for Shared Library").font(.headline)
            ScrollViewReader { proxy in
                List(tree.rows, selection: $selection) { row in
                    FolderTreeRow(row: row, tree: tree)
                }
                .overlay { placeholder }
                .task(id: attempt) {
                    selection = await tree.open(revealing: current?.path)
                    if let selection { proxy.scrollTo(selection, anchor: .center) }
                }
            }
            .frame(height: 320)
            if tree.root != nil, let error = tree.error {
                Text(error).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Choose") {
                    guard let folder = selection.flatMap(tree.folder) else { return }
                    onChoose(UploadFolder(id: folder.id, path: folder.name))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    @ViewBuilder private var placeholder: some View {
        if tree.root == nil {
            if let error = tree.error {
                ContentUnavailableView {
                    Label("Folders unavailable", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { attempt += 1 }
                }
            } else {
                ProgressView()
            }
        }
    }
}

private struct FolderTreeRow: View {
    let row: FolderTreeModel.Row
    let tree: FolderTreeModel

    var body: some View {
        let expanded = tree.expanded.contains(row.id)
        HStack(spacing: 4) {
            Button {
                if expanded { tree.collapse(row.id) } else { Task { await tree.expand(row.id) } }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Collapse \(name)" : "Expand \(name)")
            .opacity(tree.canExpand(row.id) ? 1 : 0)
            .disabled(!tree.canExpand(row.id))
            Label(name, systemImage: "folder").lineLimit(1)
            if tree.loading.contains(row.id) { ProgressView().controlSize(.mini) }
        }
        .padding(.leading, CGFloat(row.depth) * 16)
    }

    private var name: String {
        row.depth == 0 ? (tree.space == .personal ? "Personal Space" : "Shared Space") : row.folder.displayName
    }
}
