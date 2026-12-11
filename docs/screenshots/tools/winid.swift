// winid PID [LAYER]: the id of a window that process PID has on screen, for
// screencapture -l. LAYER picks which: 0, the default, for a normal window;
// 25 for a menu bar icon; 101 for an open menu.
import CoreGraphics
import Foundation

let pid = Int32(CommandLine.arguments[1])!
let layer = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 0
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid
    && (w[kCGWindowLayer as String] as? Int) == layer {
    print(w[kCGWindowNumber as String]!)
    break
}
