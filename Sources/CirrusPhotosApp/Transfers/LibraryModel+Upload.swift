import AppKit
import PhotoCache
import SynologyAPI
import UniformTypeIdentifiers

/// Where File ▸ Upload sends files: the shown collection, when a Finder drop on it would upload.
struct UploadTarget: Equatable {
    let destination: PhotoUploadDestination
    /// The menu's name for the destination.
    let title: String
    /// The Activity entry's destination name; only folders have one, as for drops.
    let activityName: String?
}

extension LibraryModel {
    /// The shown collection as an upload destination, with the same rules as the browser and
    /// album drop targets. Nil for collections that take no uploads (Favorites, People, Places,
    /// Map, filters, incoming albums) and for a Shared Library the NAS refuses. A view that only
    /// stacks takes what its source takes.
    var uploadTarget: UploadTarget? {
        guard let collection = displayedBrowserCollection.map(unstackedCollection),
              let drop = uploadDrop(on: collection, folderName: displayedFolderName) else { return nil }
        let title: String
        switch collection {
        case .library(.personal):
            title = "Personal Library"
        case .library(.shared):
            guard !sharedSpaceUnavailable, !timelineDenied(for: collection) else { return nil }
            title = "Shared Library"
        case .album:
            guard let album = album(for: collection), !album.isIncoming, canAddDrop(to: collection) else { return nil }
            title = "“\(album.name)”"
        default:
            guard let name = displayedFolderName else { return nil }
            title = "“\(name)”"
        }
        return UploadTarget(destination: drop.destination, title: title, activityName: drop.activityName)
    }

    /// Where a Finder drop on the collection's browser uploads to, with the folder's name for
    /// Activity; nil where it takes none. A library uploads to the folder chosen in Settings.
    func uploadDrop(on collection: PhotoCollectionDescriptor,
                    folderName: String? = nil) -> (destination: PhotoUploadDestination, activityName: String?)? {
        guard repository != nil else { return nil }
        switch unstackedCollection(for: collection) {
        case .library(let space):
            guard let folder = uploadFolder(for: space) else { return (.timeline(space), nil) }
            return (.folder(folder.id, space: space), folder.name)
        case .album(let id): return (.album(id), nil)
        case .folder(let id, let space): return (.folder(id, space: space), folderName)
        default: return nil
        }
    }

    /// The folder chosen for uploads to the library; nil for the NAS's own choice.
    func uploadFolder(for space: PhotoSpace) -> UploadFolder? {
        repository.flatMap { uploadFolders.folder(for: space, namespace: $0.namespace) }
    }

    func setUploadFolder(_ folder: UploadFolder?, for space: PhotoSpace) {
        guard let repository else { return }
        uploadFolders.set(folder, for: space, namespace: repository.namespace)
    }

    /// Asks for photo and video files and uploads them to `uploadTarget`, like a Finder drop.
    func chooseFilesToUpload() {
        guard let target = uploadTarget else { return }
        let panel = NSOpenPanel()
        panel.title = "Upload to \(target.title)"
        panel.prompt = "Upload"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie]
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self else { return }
            self.uploadFiles(panel.urls, to: target)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func uploadFiles(_ urls: [URL], to target: UploadTarget) {
        // The target may have changed while the panel was open.
        guard uploadTarget == target, let repository else { NSSound.beep(); return }
        let started = session.uploads.start(urls, repository: repository, destination: target.destination,
                                            destinationName: target.activityName) { [weak self] in await self?.reload() }
        if !started { NSSound.beep() }
    }
}
