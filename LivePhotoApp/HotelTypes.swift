import Foundation

// MARK: - Shared types for hotel sources (Ctrip / Meituan)
//
// iOS 15.0+ compatible. No iOS 16+ API is used in this file.

/// Which platform a parsed link came from.
enum MediaPlatform: String {
    case xiaohongshu
    case douyin
    case ctrip
    case meituan

    var displayName: String {
        switch self {
        case .xiaohongshu: return "小红书"
        case .douyin: return "抖音"
        case .ctrip: return "携程"
        case .meituan: return "美团"
        }
    }
}

/// One room-type group of hotel photos, e.g. 豪华大床房.
/// iOS has no folders like the PC app, so a group is saved to Photos
/// as an album named "<酒店名>-<房型名>" (see AlbumSaver).
struct RoomGroup: Identifiable {
    var id: String { name }
    let name: String
    let images: [ImageItem]
}
