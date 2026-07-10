import CoreGraphics
import ScreenCaptureKit

enum CaptureSource: Identifiable, Hashable {
    case display(CGDirectDisplayID, String)
    case window(CGWindowID, String, pid: pid_t)

    var id: String {
        switch self {
        case .display(let id, _): "display-\(id)"
        case .window(let id, _, _): "window-\(id)"
        }
    }

    var title: String {
        switch self {
        case .display(_, let title), .window(_, let title, _): title
        }
    }

    var isWindow: Bool {
        if case .window = self { return true }
        return false
    }
}
