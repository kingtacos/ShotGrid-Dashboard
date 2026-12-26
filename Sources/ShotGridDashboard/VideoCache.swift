import AppKit
import CryptoKit
import SwiftUI
import Foundation
import os

/// Movies already watched, kept on disk so they play from the file next time.
///
/// Playblast transcodes are a few MB, so after a movie first streams the whole
/// mp4 is saved in the background. Files are keyed like filmstrips: by the stored
/// file's path without the signed query string, so a re-upload is a new file and
/// an expired link still finds its copy. Least recently played files go first
/// once the folder is over its limit.
@MainActor
enum VideoCache {
    nonisolated static let limit: Int64 = 2 * 1024 * 1024 * 1024  // 2 GB
    private static var saving: Set<String> = []

    /// The local copy of a version's movie, if it's been saved.
    static func file(for url: URL) -> URL? {
        guard !url.isFileURL else { return nil }
        let file = diskURL(for: url)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        // Played now: keep it at the back of the eviction queue (off main thread).
        let path = file.path
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
        }
        return file
    }

    /// Downloads the whole movie once, after it has started streaming.
    static func save(_ url: URL) {
        guard !url.isFileURL else { return }
        let file = diskURL(for: url)
        guard !saving.contains(file.path), !FileManager.default.fileExists(atPath: file.path) else { return }
        saving.insert(file.path)
        Task {
            defer { saving.remove(file.path) }
            try? await Task.sleep(for: .seconds(1))  // let the stream have the bandwidth first
            guard let (temp, response) = try? await URLSession.shared.download(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: temp, to: file)
            await Task.detached(priority: .utility) { prune(file.deletingLastPathComponent()) }.value
        }
    }

    static func diskURL(for url: URL) -> URL {
        if let known = diskNames.withLock({ $0[url.path] }) { return known }  // hashed once per URL
        let digest = Insecure.SHA1.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = FilmstripStore.cacheRoot ?? FileManager.default.temporaryDirectory
        let file = root.appendingPathComponent("cache/videos/\(digest.prefix(20)).mp4")
        diskNames.withLock { $0[url.path] = file }
        return file
    }
    private static let diskNames = OSAllocatedUnfairLock<[String: URL]>(initialState: [:])

    /// Whether a movie is on disk, without touching it (for drawing code; file(for:)
    /// also marks it played, a disk write Quick Look did on every redraw).
    static func isSaved(_ url: URL) -> Bool {
        guard !url.isFileURL else { return false }
        // Checked again after 60 s once saved (pruning can remove it), 2 s while not.
        let now = Date()
        if let known = savedChecks.withLock({ $0[url.path] }), now.timeIntervalSince(known.at) < (known.saved ? 60 : 2) {
            return known.saved
        }
        let saved = FileManager.default.fileExists(atPath: diskURL(for: url).path)
        savedChecks.withLock { $0[url.path] = (saved, now) }
        return saved
    }
    private static let savedChecks = OSAllocatedUnfairLock<[String: (saved: Bool, at: Date)]>(initialState: [:])

    /// Deletes the least recently played files until the folder fits the limit.
    nonisolated private static func prune(_ folder: URL) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
        else { return }
        let entries = files.compactMap { file -> (URL, Int64, Date)? in
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (file, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(0) { $0 + $1.1 }
        for (file, size, _) in entries where total > limit {
            try? FileManager.default.removeItem(at: file)
            total -= size
        }
    }
}

/// Full-size design images, kept on disk once downloaded (keyed like videos, by
/// the stored path without the signed query), so a version opens instantly from
/// then on. Until the full image arrives, the version's thumbnail stands in.
@MainActor
@Observable
final class ImageCache {
    static let shared = ImageCache()
    private(set) var images: [String: NSImage] = [:]
    @ObservationIgnored private var diskCache: [String: NSImage] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var loading: Set<String> = []
    private static let maxImages = 16

    private func touch(_ key: String) {
        if order.last != key {
            order.removeAll { $0 == key }
            order.append(key)
        }
        while order.count > Self.maxImages {
            let evicted = order.removeFirst()
            images.removeValue(forKey: evicted)
            diskCache.removeValue(forKey: evicted)
        }
    }

    /// The full image, if it's in memory or on disk; otherwise starts loading it.
    func image(for url: URL) -> NSImage? {
        if url.isFileURL { return NSImage(contentsOf: url) }  // already local (demo data)
        let key = Self.diskURL(for: url).path
        if let image = images[key] ?? diskCache[key] {
            touch(key)
            return image
        }
        if let image = NSImage(contentsOfFile: key) {
            diskCache[key] = image
            touch(key)
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: key)
            }
            return image
        }
        load(url, key: key)
        return nil
    }

    private func load(_ url: URL, key: String) {
        guard !loading.contains(key) else { return }
        loading.insert(key)
        Task {
            defer { loading.remove(key) }
            let image: NSImage? = await Task.detached(priority: .userInitiated) {
                guard let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let image = NSImage(data: data) else { return nil }
                let file = URL(fileURLWithPath: key)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
                return image
            }.value
            if let image {
                images[key] = image
                touch(key)
            }
        }
    }

    static func diskURL(for url: URL) -> URL {
        let digest = Insecure.SHA1.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let root = FilmstripStore.cacheRoot ?? FileManager.default.temporaryDirectory
        let ext = url.pathExtension.isEmpty ? "img" : url.pathExtension.lowercased()
        return root.appendingPathComponent("cache/images/\(digest.prefix(20)).\(ext)")
    }
}

/// A design version: the cached full image, else its thumbnail while that loads.
struct DesignImage: View {
    @Environment(DashboardStore.self) private var store
    let version: MediaVersion
    let url: URL

    var body: some View {
        if let image = ImageCache.shared.image(for: url) {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
        } else if let thumb = version.thumb, let image = ThumbnailCache.image(for: store.root.appendingPathComponent(thumb)) {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    ProgressView().controlSize(.small).padding(10)
                }
        } else {
            ProgressView()
        }
    }
}
