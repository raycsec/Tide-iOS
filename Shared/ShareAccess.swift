import Foundation

/// Group access is a property of the signed process. It does not describe
/// Photo Library access and there is no runtime prompt to request it.
enum ShareAccess {
    #if MAIN_APP
    static let foregroundOnly = false
    #else
    static var foregroundOnly: Bool { Space.shared == nil }
    #endif

    static var localAction: String {
        tr(foregroundOnly ? "在此窗口下载" : "仅保存到下载")
    }
    static var localNotice: String {
        tr(foregroundOnly ? "下载后请在关闭前分享或导出文件。" : "本次仅保存到拾流，可稍后存入相册。")
    }

    // The receipt only records that this build of the extension could write
    // here. Never infer its current signature from the app's own entitlement.
    private static var receipt: URL? {
        Space.shared?.appendingPathComponent(".tide-share-visit")
    }
    private static var build: Data? {
        guard let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        return Data(number.utf8)
    }

    #if MAIN_APP
    static var lastVisit: Date? {
        guard let receipt, let build, StorageMaintenance.read(receipt,limit:1024) == build else { return nil }
        return try? receipt.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    #else
    static func recordVisit() {
        guard let receipt, let build, build.count<=1024, StorageMaintenance.directory(receipt.deletingLastPathComponent()) else { return }
        try? build.write(to: receipt, options: .atomic)
    }
    #endif
}
