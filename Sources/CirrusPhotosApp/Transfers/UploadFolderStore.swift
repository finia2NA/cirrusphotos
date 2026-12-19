import Foundation
import Observation
import SynologyAPI

/// The NAS folder that uploads to a library go to.
struct UploadFolder: Codable, Equatable {
    let id: Int64
    /// The folder's path in its space when it was chosen, for display.
    let path: String

    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// The chosen upload folder of each library, per account, since folder IDs are only unique there.
@MainActor
@Observable
final class UploadFolderStore {
    @ObservationIgnored private let defaults: UserDefaults
    private var revision = 0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Nil when the NAS chooses, which is its PhotoLibrary folder.
    func folder(for space: PhotoSpace, namespace: String) -> UploadFolder? {
        _ = revision
        return defaults.data(forKey: Self.key(for: space, namespace: namespace))
            .flatMap { try? JSONDecoder().decode(UploadFolder.self, from: $0) }
    }

    func set(_ folder: UploadFolder?, for space: PhotoSpace, namespace: String) {
        defaults.set(folder.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key(for: space, namespace: namespace))
        revision += 1
    }

    static func forget(namespace: String, defaults: UserDefaults = .standard) {
        for space in PhotoSpace.allCases { defaults.removeObject(forKey: key(for: space, namespace: namespace)) }
    }

    private static func key(for space: PhotoSpace, namespace: String) -> String { "uploadFolder.\(space.rawValue).\(namespace)" }
}
