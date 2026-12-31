#if os(macOS)
import AppKit
#endif
#if os(macOS)
final class DownloadLifecycle:NSObject,NSApplicationDelegate{
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{false}
}
#endif
