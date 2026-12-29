import Foundation

/// AirPlay 屏幕（屏幕镜像 / 隔空播放投屏，vendor/model 为 Apple 写入的 'aapl'/'airp'）。
/// 这类屏幕的虚拟显示对象生命周期归系统 AirPlay 会话管：外部用 SLSConfigureDisplayEnabled
/// 强关会让 AirPlayUIAgent 直接销毁虚拟屏并断开投屏流，事后无法靠 enable 恢复。
/// 因此 Crisp 一律不关闭这类屏幕，开关只由用户在系统「屏幕镜像」里手动操作。
enum AirPlayDisplayGuard {
    static let vendorID: UInt32 = 0x6161706C  // 'aapl'
    static let modelID: UInt32 = 0x61697270   // 'airp'

    static func isAirPlay(vendor: UInt32, model: UInt32, coreDisplayIsAirPlay: Bool = false) -> Bool {
        coreDisplayIsAirPlay || (vendor == vendorID && model == modelID)
    }
}
