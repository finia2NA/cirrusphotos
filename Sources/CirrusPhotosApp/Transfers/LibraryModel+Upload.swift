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
        guard repository != nil, let collection = displayedBrowserCollection.map(unstackedCollection) else { return nil }
        switch collection {
        case .library(.personal):
            return UploadTarget(destination: .timeline(.personal), title: "Personal Library", activityName: nil)
        case .library(.shared):
            guard !sharedSpaceUnavailable, !timelineDenied(for: collection) else { return nil }
            return UploadTarget(destination: .timeline(.shared), title: "Shared Library", activityName: nil)
        case .album(let id):
            guard let album = album(for: collection), !album.isIncoming, canAddDrop(to: collection) else { return nil }
            return UploadTarget(destination: .album(id), title: "“\(album.name)”", activityName: nil)
        case .folder(let id, let space):
            guard let name = displayedFolderName else { return nil }
            return UploadTarget(destination: .folder(id, space: space), title: "“\(name)”", activityName: name)
        default:
            return nil
        }
    }

    /// Where a Finder drop on the collection's browser uploads to; nil where it takes none.
    func dropDestination(for collection: PhotoCollectionDescriptor) -> PhotoUploadDestination? {
        switch unstackedCollection(for: collection) {
        case .library(let space): .timeline(space)
        case .album(let id): .album(id)
        case .folder(let id, let space): .folder(id, space: space)
        default: nil
        }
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
