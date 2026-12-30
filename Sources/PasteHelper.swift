import Cocoa
import Carbon.HIToolbox

enum PasteHelper {
    static func pasteText(_ text: String, restoreClipboard: Bool) {
        let pasteboard = NSPasteboard.general

        var savedTypesAndData: [(NSPasteboard.PasteboardType, Data)] = []
        if restoreClipboard, let firstItem = pasteboard.pasteboardItems?.first {
            for type in firstItem.types {
                if let data = firstItem.data(forType: type) {
                    savedTypesAndData.append((type, data))
                }
            }
        }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let injectedChangeCount = pasteboard.changeCount

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.020) {
            sendCommandV()

            guard restoreClipboard, !savedTypesAndData.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                if pasteboard.changeCount == injectedChangeCount {
                    pasteboard.clearContents()
                    let restoredItem = NSPasteboardItem()
                    for (type, data) in savedTypesAndData {
                        restoredItem.setData(data, forType: type)
                    }
                    pasteboard.writeObjects([restoredItem])
                }
            }
        }
    }

    private static func sendCommandV() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let keyCode = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
