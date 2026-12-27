import Foundation
import UIKit
import WebKit

/// The default WebKit store is shared with account pages. Serialize manual
/// and automatic requests and keep an interrupted pass durable until it ends.
@MainActor enum WebCacheReclaimer {
    static let didClear = Notification.Name("TideDownloadWebCacheDidClear")
    private static let key = "web.cleanup.main.v1"
    private static let types: Set<String> = [
        WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeFetchCache
    ]
    private static let pages = NSHashTable<WKWebView>.weakObjects()
    private static var pending = DownloadCacheSites(UserDefaults.standard.stringArray(forKey:key) ?? [])
    private static var processing = DownloadCacheSites()
    private static var worker: Task<Void,Never>?
    private static var manual = false

    static func opened(_ page: WKWebView) { pages.add(page) }
    static func closed(_ page: WKWebView) {
        pages.remove(page)
        queueIdle()
    }

    private static func persist() {
        var all = pending
        all.include(processing.keys)
        if all.keys.isEmpty { UserDefaults.standard.removeObject(forKey:key) }
        else { UserDefaults.standard.set(Array(all.keys),forKey:key) }
    }

    static func enqueue(_ keys: Set<String>) {
        if pending.include(keys) { persist() }
    }

    static func resume() {
        if Space.shared != nil,
           let handoff = Space.defaults.stringArray(forKey:DownloadCacheSites.shareKey) {
            enqueue(DownloadCacheSites(handoff).keys)
            if Space.defaults.stringArray(forKey:DownloadCacheSites.shareKey) == handoff {
                Space.defaults.removeObject(forKey:DownloadCacheSites.shareKey)
            }
        }
        queueIdle()
    }

    private static var ready: Bool {
        !manual && UIApplication.shared.applicationState == .active &&
            Transfers.shared.inventoryCurrent && Transfers.shared.activeCount == 0 && pages.allObjects.isEmpty
    }

    static func queueIdle() {
        guard worker == nil, !pending.keys.isEmpty, ready else { return }
        worker = Task(priority:.utility) {
            defer {
                worker = nil
                queueIdle()
            }
            // One wake for a burst of completions, never a timer per file.
            do { try await Task.sleep(for:.seconds(1)) } catch { return }
            guard ready, !pending.keys.isEmpty else { return }
            processing = pending
            pending = DownloadCacheSites()
            let store = WKWebsiteDataStore.default()
            let records = await store.dataRecords(ofTypes:types)
            // A new download or login may have begun during enumeration.
            if ready {
                let matches = records.filter {
                    processing.keys.contains(HistoryItem.hexDigest($0.displayName.lowercased()))
                }
                if !matches.isEmpty {
                    await store.removeData(ofTypes:types,for:matches)
                    NotificationCenter.default.post(name:didClear,object:nil)
                }
            } else {
                pending.include(processing.keys)
            }
            processing = DownloadCacheSites()
            persist()
        }
    }

    // StorageSchedule serializes manual requests. New downloads that finish
    // while WebKit is clearing retain a separate pending set.
    static func clearAll() async {
        manual = true
        worker?.cancel()
        await worker?.value
        processing = pending
        pending = DownloadCacheSites()
        await WKWebsiteDataStore.default().removeData(ofTypes:types,modifiedSince:.distantPast)
        processing = DownloadCacheSites()
        persist()
        manual = false
        queueIdle()
    }
}
