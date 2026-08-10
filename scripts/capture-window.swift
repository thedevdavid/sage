//
//  capture-window.swift
//
//  Capture a PNG screenshot of an app's window programmatically — even a
//  MenuBarExtra popover, which the interactive screenshot UI can't grab
//  ("Unable to capture window image") because it closes on focus change.
//
//  Uses ScreenCaptureKit: finds the app's on-screen windows via
//  SCShareableContent. Closed MenuBarExtra popovers don't appear there, so if
//  none is visible it opens the popover itself — pressing the menu bar extra
//  through the Accessibility API (falling back to a synthetic click) — then
//  captures the window with SCScreenshotManager.
//
//  Usage:
//    capture-window <output.png> [--app-name <name>] [--timeout <seconds>] [--radius <points>]
//    capture-window --list [--app-name <name>]
//
//  Build & package (must run as an .app so macOS attributes Screen Recording /
//  Accessibility permission to this tool rather than the host terminal):
//    scripts/build-capture-window.sh
//

import ScreenCaptureKit
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct Options {
    var output: String? = nil
    var appName: String = "sage"
    var timeout: TimeInterval = 180
    var listOnly: Bool = false
    var radius: CGFloat = 8.5
}

func parseArgs() -> Options {
    var opts = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    while !args.isEmpty {
        let arg = args.removeFirst()
        switch arg {
        case "--list":
            opts.listOnly = true
        case "--app-name":
            guard let value = args.first else { fatalError("--app-name requires a value") }
            opts.appName = value
            args.removeFirst()
        case "--timeout":
            guard let value = args.first, let seconds = TimeInterval(value) else {
                fatalError("--timeout requires a number of seconds")
            }
            opts.timeout = seconds
            args.removeFirst()
        case "--radius":
            guard let value = args.first, let points = Double(value) else {
                fatalError("--radius requires a number of points")
            }
            opts.radius = points
            args.removeFirst()
        default:
            if arg.hasPrefix("--") { fatalError("unknown option: \(arg)") }
            opts.output = arg
        }
    }
    if !opts.listOnly && opts.output == nil {
        fatalError("usage: capture-window <output.png> [--app-name <name>] [--timeout <seconds>] [--radius <points>]")
    }
    return opts
}

func err(_ message: String) {
    FileHandle.standardError.write("\(message)\n".data(using: .utf8)!)
}

func appWindows(_ appName: String) async throws -> [SCWindow] {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    return content.windows.filter {
        $0.owningApplication?.applicationName.localizedCaseInsensitiveContains(appName) ?? false
    }
}


func ensureScreenRecording(timeout: TimeInterval) -> Bool {
    if CGPreflightScreenCaptureAccess() { return true }
    err("Screen Recording permission needed — click Allow in the system dialog.")
    _ = CGRequestScreenCaptureAccess()
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if CGPreflightScreenCaptureAccess() { return true }
        Thread.sleep(forTimeInterval: 1)
    }
    return false
}

func ensureAccessibility(timeout: TimeInterval) -> Bool {
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    if AXIsProcessTrustedWithOptions([key: false] as CFDictionary) { return true }
    err("Accessibility permission needed — click Allow in the system dialog.")
    _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if AXIsProcessTrustedWithOptions([key: false] as CFDictionary) { return true }
        Thread.sleep(forTimeInterval: 1)
    }
    return false
}

func click(at point: CGPoint) {
    let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
    let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
    down?.post(tap: .cghidEventTap)
    usleep(50_000)
    up?.post(tap: .cghidEventTap)
}

/// Locate the app's menu bar extra via the Accessibility API and click it.
/// AXPress is reported as supported but is a no-op for MenuBarExtra popovers
/// (macOS 26), so a synthetic click at the item's center is used instead.
func clickMenuBarExtra(pid: pid_t) -> Bool {
    let app = AXUIElementCreateApplication(pid)
    var extrasBar: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXExtrasMenuBarAttribute as CFString, &extrasBar) == .success,
          let menuBar = extrasBar
    else { return false }
    var children: CFTypeRef?
    guard AXUIElementCopyAttributeValue(menuBar as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
          let items = children as? [AXUIElement], !items.isEmpty
    else { return false }
    for item in items {
        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &sizeValue) == .success
        else { continue }
        var position = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posValue as! AXValue, .cgPoint, &position)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        click(at: CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2))
    }
    return true
}

/// PIDs of running processes whose name matches, via NSRunningApplication.
/// A MenuBarExtra that has never been opened has no popover window in
/// CGWindowList yet, so window-based discovery alone can't find it.
func runningAppPIDs(_ appName: String) -> [pid_t] {
    NSWorkspace.shared.runningApplications
        .filter { ($0.localizedName ?? "").caseInsensitiveCompare(appName) == .orderedSame }
        .map(\.processIdentifier)
}

/// Offscreen windows owned by the app, from the raw window list. ScreenCaptureKit
/// hides closed MenuBarExtra popovers entirely; CGWindowList still shows them.
func offscreenAppWindows(_ appName: String) -> [(pid: pid_t, frame: CGRect)] {
    let list = CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]] ?? []
    var result: [(pid_t, CGRect)] = []
    for window in list {
        guard let owner = window[kCGWindowOwnerName as String] as? String,
              owner.caseInsensitiveCompare(appName) == .orderedSame,
              let pid = window[kCGWindowOwnerPID as String] as? Int32,
              let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
              let width = bounds["Width"], let height = bounds["Height"],
              height > 100 // popover-sized, not a status item
        else { continue }
        result.append((pid, CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: width, height: height)))
    }
    return result
}

/// Capture the popover as a *screen region* (so vibrancy renders correctly),
/// then mask it to the window's rounded-rect shape and composite it onto a
/// transparent canvas with a synthesized macOS-style drop shadow — the same
/// look ⌘⇧4+Space produces, which neither capture mode yields on its own:
/// region capture includes whatever is behind the window, and isolated-window
/// capture loses the vibrancy material (flat dim grey).
func capture(_ window: SCWindow, to output: String, radius: CGFloat) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) })
            ?? content.displays.first else {
        err("No display found.")
        exit(1)
    }

    // 1. Region capture of exactly the window frame — fully composited pixels.
    let local = window.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let scale = CGFloat(filter.pointPixelScale)
    let config = SCStreamConfiguration()
    config.sourceRect = local
    config.width = Int(local.width * scale)
    config.height = Int(local.height * scale)
    config.showsCursor = false
    config.captureResolution = .best
    let region = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

    let bodyW = Int(local.width * scale)
    let bodyH = Int(local.height * scale)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

    // 2. Mask to the window's rounded-rect shape. The region's outermost
    //    pixels blend with the real background behind the window, so the image
    //    is drawn outset by 1px: visible edge pixels come from just inside.
    guard let maskCtx = CGContext(data: nil, width: bodyW, height: bodyH, bitsPerComponent: 8,
                                  bytesPerRow: bodyW * 4, space: colorSpace, bitmapInfo: bitmapInfo) else {
        err("Failed to create graphics context.")
        exit(1)
    }
    let cornerRadius = radius * scale
    maskCtx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: bodyW, height: bodyH),
                            cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
    maskCtx.clip()
    maskCtx.draw(region, in: CGRect(x: -1, y: -1, width: bodyW + 2, height: bodyH + 2))
    guard let masked = maskCtx.makeImage() else {
        err("Failed to mask window image.")
        exit(1)
    }

    // 3. Composite onto a transparent canvas with a drop shadow derived from
    //    the masked shape (macOS window-screenshot look).
    let margin = Int(30 * scale)
    let canvasW = bodyW + margin * 2
    let canvasH = bodyH + margin * 2
    guard let canvas = CGContext(data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8,
                                 bytesPerRow: canvasW * 4, space: colorSpace, bitmapInfo: bitmapInfo) else {
        err("Failed to create graphics context.")
        exit(1)
    }
    canvas.setShadow(offset: CGSize(width: 0, height: -8 * scale),
                     blur: 22 * scale,
                     color: CGColor(gray: 0, alpha: 0.3))
    canvas.draw(masked, in: CGRect(x: margin, y: margin, width: bodyW, height: bodyH))
    guard let final = canvas.makeImage() else {
        err("Failed to render final image.")
        exit(1)
    }

    guard let png = NSBitmapImageRep(cgImage: final).representation(using: .png, properties: [:]) else {
        err("Failed to encode PNG.")
        exit(1)
    }
    let url = URL(fileURLWithPath: output)
    try png.write(to: url)
    print(url.path)
}

struct Runner {
    static func main() async throws {
        let opts = parseArgs()

        guard ensureScreenRecording(timeout: opts.timeout) else {
            err("Screen Recording permission not granted in time. Re-run this tool after allowing it.")
            exit(1)
        }

        if opts.listOnly {
            // Raw CGWindowList view — shows status items and other windows
            // that ScreenCaptureKit's SCShareableContent filters out.
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
                err("CGWindowListCopyWindowInfo returned nothing.")
                exit(1)
            }
            for window in list {
                let owner = window[kCGWindowOwnerName as String] as? String ?? "?"
                let pid = window[kCGWindowOwnerPID as String] as? Int ?? 0
                let wid = window[kCGWindowNumber as String] as? Int ?? 0
                let layer = window[kCGWindowLayer as String] as? Int ?? 0
                let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
                print("\(wid)\t\(owner) (\(pid))\tlayer=\(layer)\t\(bounds)")
            }
            return
        }

        let deadline = Date().addingTimeInterval(opts.timeout)
        var popover: SCWindow?
        var pressed = false

        while popover == nil && Date() < deadline {
            // Already open? Capture any on-screen, popover-sized window of the app.
            let onscreen = try await appWindows(opts.appName)
            // The real popover sits fully on screen below the menu bar; sage
            // also reports a larger container window hanging above y=0 — skip it.
            popover = onscreen
                .filter { $0.frame.height > 100 && $0.frame.minY >= 0 }
                .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            if popover != nil { break }

            // Popover is closed: find the app process and open it by clicking
            // its menu bar extra.
            let candidates = offscreenAppWindows(opts.appName)
            var pids = Set(candidates.map(\.pid))
            if pids.isEmpty { pids = Set(runningAppPIDs(opts.appName)) }
            guard !pids.isEmpty else {
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            if !pressed {
                guard ensureAccessibility(timeout: deadline.timeIntervalSinceNow) else {
                    err("Accessibility permission not granted in time.")
                    exit(1)
                }
                pressed = true
            }
            // Click once per process — the click toggles the popover, so a
            // second click on the same process would immediately close it.
            err("Opening the \"\(opts.appName)\" menu bar popover…")
            for pid in pids {
                if !clickMenuBarExtra(pid: pid), let frame = candidates.first(where: { $0.pid == pid })?.frame {
                    // Fallback: synthetic click above the popover's anchor point.
                    click(at: CGPoint(x: frame.midX, y: 19))
                }
            }
            // Let the popover's open animation settle before the next check.
            try await Task.sleep(nanoseconds: 700_000_000)
        }

        guard let window = popover else {
            err("No capturable window owned by app \"\(opts.appName)\" appeared within \(Int(opts.timeout))s. Is the app running?")
            exit(1)
        }

        try await capture(window, to: opts.output!, radius: opts.radius)
    }
}

let semaphore = DispatchSemaphore(value: 0)
Task {
    do {
        try await Runner.main()
        semaphore.signal()
    } catch {
        err("error: \(error)")
        exit(1)
    }
}
semaphore.wait()
