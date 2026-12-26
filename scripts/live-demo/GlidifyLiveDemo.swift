import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit

// Native macOS live-UI demo recorder & full-bleed camera composer for Glidify.
// - `record`: brings live Glidify.app onscreen, drives real CGEvent mouse moves,
//   clicks, and scrolls across the real UI, captures 60 fps frames via
//   ScreenCaptureKit, and writes `raw.mp4` + `events.json`.
// - `compose`: reads `raw.mp4` + `events.json` and renders a full-bleed 60 fps
//   video (no borders, no captions, no end card) with C1-continuous ease-in-out
//   dolly zoom (`cubic-bezier(0.65, 0, 0.35, 1)`) and smoothed cursor telemetry.

// MARK: - Data model

struct Point2D: Codable {
    var x: Double
    var y: Double
}

struct CursorSample: Codable {
    var t: Double
    var x: Double // normalized 0..1 inside captured sourceRect
    var y: Double
    var alpha: Double // 0 = hidden, 1 = visible
}

struct ClickEvent: Codable {
    var t: Double
    var x: Double // normalized 0..1 inside captured sourceRect
    var y: Double
    var label: String
}

struct ZoomSegment: Codable {
    var startT: Double
    var endT: Double
    var scale: Double
    var focusX: Double // normalized 0..1 inside captured sourceRect
    var focusY: Double
}

struct CaptionSegment: Codable {
    var startT: Double
    var endT: Double
    var title: String
    var detail: String
}

struct EventsManifest: Codable {
    var sourceWidth: Int
    var sourceHeight: Int
    var fps: Int
    var duration: Double
    var cursor: [CursorSample]
    var clicks: [ClickEvent]
    var zooms: [ZoomSegment]
    var captions: [CaptionSegment]
}

// MARK: - Easing (symmetric cinema curves per motion guidelines)

private func cubicBezier(_ p1x: Double, _ p1y: Double, _ p2x: Double, _ p2y: Double, _ x: Double) -> Double {
    let clamped = max(0.0, min(1.0, x))
    if clamped == 0.0 || clamped == 1.0 { return clamped }
    var u = clamped
    for _ in 0 ..< 10 {
        let inv = 1.0 - u
        let bx = 3.0 * inv * inv * u * p1x + 3.0 * inv * u * u * p2x + u * u * u
        let dx = 3.0 * inv * inv * p1x + 6.0 * inv * u * (p2x - p1x) + 3.0 * u * u * (1.0 - p2x)
        if abs(dx) < 1e-7 { break }
        u = max(0.0, min(1.0, u - (bx - clamped) / dx))
    }
    let inv = 1.0 - u
    return 3.0 * inv * inv * u * p1y + 3.0 * inv * u * u * p2y + u * u * u
}

/// Cursor glide curve: smooth deceleration into target.
private func cursorEase(_ t: Double) -> Double {
    cubicBezier(0.22, 1.0, 0.36, 1.0, t)
}

/// Camera dolly curve: symmetric ease-in-out so zoom launches and settles without jerk.
private func cameraEase(_ t: Double) -> Double {
    cubicBezier(0.65, 0.0, 0.35, 1.0, t)
}

/// Click ring expansion curve: fast start, gentle fade-out.
private func easeOutCubic(_ t: Double) -> Double {
    let inv = 1.0 - max(0.0, min(1.0, t))
    return 1.0 - inv * inv * inv
}

// MARK: - Window / Display helpers

private let glidifyBundleId = "com.qupe.Glidify"

private func findWindowInfo(ownerName: String, titleContains: String? = nil, minWidth: CGFloat = 300) -> (id: CGWindowID, rect: CGRect)? {
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: (id: CGWindowID, rect: CGRect, area: CGFloat)?
    for info in list {
        guard (info[kCGWindowOwnerName as String] as? String) == ownerName,
              (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
              let idNum = info[kCGWindowNumber as String] as? UInt32,
              let dict = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
              rect.width >= minWidth,
              rect.height >= 200
        else { continue }
        let title = (info[kCGWindowName as String] as? String) ?? ""
        if let needle = titleContains, !title.localizedCaseInsensitiveContains(needle) {
            continue
        }
        let area = rect.width * rect.height
        if best == nil || area > best!.area {
            best = (CGWindowID(idNum), rect, area)
        }
    }
    return best.map { ($0.id, $0.rect) }
}

private func getAXMainWindow(pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val) == .success,
          let wins = val as? [AXUIElement]
    else { return nil }
    for w in wins {
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let sv = sizeRef
        {
            var s = CGSize.zero
            AXValueGetValue(sv as! AXValue, .cgSize, &s)
            if s.width >= 900 && s.height >= 550 {
                return w
            }
        }
    }
    return wins.first
}

private func readAXFrame(_ el: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
          let pv = posRef, let sv = sizeRef
    else { return nil }
    var p = CGPoint.zero
    var s = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &p)
    AXValueGetValue(sv as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}

private func setAXFrame(_ el: AXUIElement, rect: CGRect) {
    var origin = rect.origin
    var size = rect.size
    if let pVal = AXValueCreate(.cgPoint, &origin) {
        AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pVal)
    }
    if let sVal = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sVal)
    }
}

private func runAppleScript(_ source: String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", source]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()
}

// MARK: - Live ScreenCaptureKit recorder

final class StreamRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let queue = DispatchQueue(label: "com.qupe.glidify.demo.writer")
    private var started = false
    private var firstPTS: CMTime?
    private(set) var firstFrameUptime: TimeInterval?
    private var lastPTS: CMTime = .zero
    private var failedError: Error?

    init(outputURL: URL, width: Int, height: Int, fps: Int) throws {
        try? FileManager.default.removeItem(at: outputURL)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 26_000_000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw NSError(domain: "GlidifyLiveDemo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input to AVAssetWriter"])
        }
        writer.add(input)
        super.init()
    }

    func start() throws {
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "GlidifyLiveDemo", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetWriter"])
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete || status == .idle
        else { return }
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

        queue.sync {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if !started {
                writer.startSession(atSourceTime: pts)
                firstPTS = pts
                firstFrameUptime = ProcessInfo.processInfo.systemUptime
                started = true
            }
            if input.isReadyForMoreMediaData && pts >= lastPTS {
                input.append(sampleBuffer)
                lastPTS = pts
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        failedError = error
    }

    func finish() async throws -> Double {
        if let err = failedError { throw err }
        var duration = 0.0
        queue.sync {
            if let f = firstPTS {
                duration = max(0.0, CMTimeGetSeconds(CMTimeSubtract(lastPTS, f)))
            }
            input.markAsFinished()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "GlidifyLiveDemo", code: 3, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed"])
        }
        return duration
    }
}

// MARK: - Real CGEvent choreography

final class LiveDriver {
    let sourceRect: CGRect // top-left global display coordinates (matching CGEvent)
    let startWallTime: TimeInterval
    private(set) var cursorPos: CGPoint
    private(set) var cursorAlpha: Double = 0.0
    private(set) var cursorSamples: [CursorSample] = []
    private(set) var clicks: [ClickEvent] = []
    private(set) var zooms: [ZoomSegment] = []
    private(set) var captions: [CaptionSegment] = []

    init(sourceRect: CGRect, originUptime: TimeInterval) {
        self.sourceRect = sourceRect
        self.startWallTime = originUptime
        self.cursorPos = CGPoint(x: sourceRect.minX + sourceRect.width * 0.50, y: sourceRect.minY + sourceRect.height * 0.48)
        warpMouse(to: cursorPos)
        recordCursor(cursorPos)
    }

    var now: Double {
        ProcessInfo.processInfo.systemUptime - startWallTime
    }

    func absPoint(_ nx: Double, _ ny: Double, inside rect: CGRect? = nil) -> CGPoint {
        let r = rect ?? sourceRect
        return CGPoint(x: r.minX + r.width * nx, y: r.minY + r.height * ny)
    }

    private func normalized(_ p: CGPoint) -> Point2D {
        Point2D(
            x: max(-0.1, min(1.1, Double((p.x - sourceRect.minX) / sourceRect.width))),
            y: max(-0.1, min(1.1, Double((p.y - sourceRect.minY) / sourceRect.height))),
        )
    }

    private func recordCursor(_ p: CGPoint) {
        let n = normalized(p)
        cursorSamples.append(CursorSample(t: now, x: n.x, y: n.y, alpha: cursorAlpha))
    }

    private func warpMouse(to p: CGPoint) {
        let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        ev?.post(tap: .cghidEventTap)
        cursorPos = p
    }

    func wait(_ seconds: Double) {
        let target = now + seconds
        while now < target {
            recordCursor(cursorPos)
            usleep(16_000)
        }
    }

    func fadeCursor(to targetAlpha: Double, duration: Double) {
        let from = cursorAlpha
        let start = now
        let steps = max(6, Int(duration * 60.0))
        for i in 1 ... steps {
            let raw = Double(i) / Double(steps)
            cursorAlpha = from + (targetAlpha - from) * cursorEase(raw)
            recordCursor(cursorPos)
            let deadline = start + duration * raw
            let rem = deadline - now
            if rem > 0.001 {
                usleep(useconds_t(rem * 1_000_000))
            }
        }
        cursorAlpha = targetAlpha
        recordCursor(cursorPos)
    }

    func hideCursor(duration: Double = 0.28) {
        if cursorAlpha <= 0.01 {
            cursorAlpha = 0.0
            recordCursor(cursorPos)
            return
        }
        fadeCursor(to: 0.0, duration: duration)
    }

    func glide(to target: CGPoint, duration: Double, show: Bool = true) {
        let from = cursorPos
        let startAlpha = cursorAlpha
        let start = now
        let steps = max(8, Int(duration * 60.0))
        let fadeInPortion = 0.35
        for i in 1 ... steps {
            let raw = Double(i) / Double(steps)
            let p = cursorEase(raw)
            if show && startAlpha < 1.0 {
                let fp = min(1.0, raw / fadeInPortion)
                cursorAlpha = startAlpha + (1.0 - startAlpha) * cursorEase(fp)
            }
            let pt = CGPoint(x: from.x + (target.x - from.x) * p, y: from.y + (target.y - from.y) * p)
            warpMouse(to: pt)
            recordCursor(pt)
            let deadline = start + duration * raw
            let rem = deadline - now
            if rem > 0.001 {
                usleep(useconds_t(rem * 1_000_000))
            }
        }
        if show { cursorAlpha = 1.0 }
        warpMouse(to: target)
        recordCursor(target)
    }

    func click(label: String, holdSeconds: Double = 0.045) {
        let p = cursorPos
        let n = normalized(p)
        let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
        let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        clicks.append(ClickEvent(t: now, x: n.x, y: n.y, label: label))
        down?.post(tap: .cghidEventTap)
        usleep(useconds_t(holdSeconds * 1_000_000))
        up?.post(tap: .cghidEventTap)
        recordCursor(p)
    }

    /// Silky trackpad-like continuous scroll at 120 Hz with symmetric ease-in-out
    /// and native macOS scrollPhase (.began -> .changed -> .ended).
    func smoothScroll(totalDy: Double, duration: Double) {
        let tickHz = 120.0
        let steps = max(24, Int(duration * tickHz))
        let start = now
        var sentY = 0.0
        for i in 0 ... steps {
            let raw = Double(i) / Double(steps)
            let targetY = totalDy * cameraEase(raw)
            let delta = Int32(round(targetY - sentY))
            sentY += Double(delta)
            let phase: Int64 = (i == 0) ? 1 : (i == steps ? 4 : 2) // 1=began, 2=changed, 4=ended
            if delta != 0 || phase != 2 {
                if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) {
                    ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                    ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(delta))
                    ev.post(tap: .cghidEventTap)
                }
            }
            recordCursor(cursorPos)
            let deadline = start + duration * raw
            let rem = deadline - now
            if rem > 0.0005 {
                usleep(useconds_t(rem * 1_000_000))
            }
        }
    }

    func sendKey(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        usleep(40_000)
        up?.post(tap: .cghidEventTap)
        recordCursor(cursorPos)
    }

    func addZoom(startT: Double, endT: Double, scale: Double, focusX: Double, focusY: Double) {
        zooms.append(ZoomSegment(startT: startT, endT: endT, scale: scale, focusX: focusX, focusY: focusY))
    }

    func addCaption(startT: Double, endT: Double, title: String, detail: String) {
        captions.append(CaptionSegment(startT: startT, endT: endT, title: title, detail: detail))
    }
}

private func runCmd(_ path: String, _ args: [String]) -> String? {
    guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
    let proc = Process()
    let pipe = Pipe()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    } catch {
        return nil
    }
}

private func findOffscreenGlidifyWindowID() -> CGWindowID? {
    let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
    for info in list {
        guard (info[kCGWindowOwnerName as String] as? String) == "Glidify",
              (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
              (info[kCGWindowName as String] as? String) == "Glidify",
              let idNum = info[kCGWindowNumber as String] as? UInt32
        else { continue }
        return CGWindowID(idNum)
    }
    return nil
}

private func yabaiFocusedSpaceIndex() -> Int? {
    guard let out = runCmd("/opt/homebrew/bin/yabai", ["-m", "query", "--spaces", "--space"]),
          let data = out.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let idx = obj["index"] as? Int
    else { return nil }
    return idx
}

private func yabaiFocusWindow(_ winID: CGWindowID) {
    _ = runCmd("/opt/homebrew/bin/yabai", ["-m", "window", "--focus", "\(winID)"])
}

private func yabaiFocusSpace(_ idx: Int) {
    _ = runCmd("/opt/homebrew/bin/yabai", ["-m", "space", "--focus", "\(idx)"])
}

private func runGlidifyCLI(_ args: [String]) -> String? {
    let bin = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/glidify")
    return runCmd(bin, args)
}

private func readBoolDefault(domain: String, key: String) -> Bool {
    guard let out = runCmd("/usr/bin/defaults", ["read", domain, key]) else { return true }
    let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == "1" || trimmed.lowercased() == "true"
}

private func readPlaybackStatus() -> (isPlaying: Bool, volume: Int, title: String, artist: String, durationMs: Int, positionMs: Int)? {
    guard let out = runGlidifyCLI(["status"]),
          let data = out.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    let playing = obj["is_playing"] as? Bool ?? false
    let vol = obj["volume_percent"] as? Int ?? 100
    let title = obj["title"] as? String ?? ""
    let artist = obj["artist"] as? String ?? ""
    let dur = obj["duration_ms"] as? Int ?? 0
    let pos = obj["position_ms"] as? Int ?? 0
    return (playing, vol, title, artist, dur, pos)
}

private func clickMenuItem(menu: String, item: String) {
    runAppleScript("tell application \"System Events\" to tell process \"Glidify\" to click menu item \"\(item)\" of menu \"\(menu)\" of menu bar 1")
}

private func readStringDefault(domain: String, key: String) -> String? {
    runCmd("/usr/bin/defaults", ["read", domain, key])?.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func writeDefault(domain: String, key: String, args: [String]) {
    _ = runCmd("/usr/bin/defaults", ["write", domain, key] + args)
}

private func postRawClick(_ pt: CGPoint, right: Bool = false) {
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(50_000)
    let downType: CGEventType = right ? .rightMouseDown : .leftMouseDown
    let upType: CGEventType = right ? .rightMouseUp : .leftMouseUp
    let btn: CGMouseButton = right ? .right : .left
    CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: btn)?.post(tap: .cghidEventTap)
    usleep(40_000)
    CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: btn)?.post(tap: .cghidEventTap)
}

private func pasteIntoFocusedField(_ text: String) {
    let pb = NSPasteboard.general
    let saved = pb.string(forType: .string)
    pb.clearContents()
    pb.setString(text, forType: .string)
    clickMenuItem(menu: "Edit", item: "Select All")
    usleep(80_000)
    clickMenuItem(menu: "Edit", item: "Paste")
    usleep(120_000)
    let dn = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)
    let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false)
    dn?.post(tap: .cghidEventTap)
    usleep(35_000)
    up?.post(tap: .cghidEventTap)
    usleep(180_000)
    if let saved {
        pb.clearContents()
        pb.setString(saved, forType: .string)
    }
}

private func runRecord(outDir: URL, prepareQueue: Bool, track1Query: String, track2Query: String, track1StartSec: Int, track2SeekSec: Double, recordVolume: Int) async throws {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    guard AXIsProcessTrusted() else {
        throw NSError(domain: "GlidifyLiveDemo", code: 10, userInfo: [NSLocalizedDescriptionKey: "Accessibility permission is required to send real clicks"])
    }
    guard CGPreflightScreenCaptureAccess() else {
        throw NSError(domain: "GlidifyLiveDemo", code: 11, userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission is required for ScreenCaptureKit"])
    }

    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: glidifyBundleId).first else {
        throw NSError(domain: "GlidifyLiveDemo", code: 12, userInfo: [NSLocalizedDescriptionKey: "Glidify.app is not running"])
    }

    // Save state to restore cleanly at exit.
    let origSpace = yabaiFocusedSpaceIndex()
    let origSidebarVisible = readBoolDefault(domain: glidifyBundleId, key: "windowSidebarVisible")
    let origVizEnabled = readBoolDefault(domain: glidifyBundleId, key: "fullScreenCircularVisualizer")
    let origVizStyle = readStringDefault(domain: glidifyBundleId, key: "fullScreenVisualizerStyle") ?? "bars"
    let origStatus = readPlaybackStatus()
    var switchedSpace = false
    var touchedPlayback = false

    if findWindowInfo(ownerName: "Glidify", titleContains: "Glidify", minWidth: 900) == nil,
       let offscreenID = findOffscreenGlidifyWindowID()
    {
        yabaiFocusWindow(offscreenID)
        switchedSpace = true
        usleep(950_000)
    }

    runAppleScript("tell application \"Glidify\" to activate")
    var mainInfo: (id: CGWindowID, rect: CGRect)?
    for _ in 0 ..< 40 {
        if let found = findWindowInfo(ownerName: "Glidify", titleContains: "Glidify", minWidth: 900) {
            mainInfo = found
            break
        }
        usleep(100_000)
    }
    guard mainInfo != nil else {
        if switchedSpace, let s = origSpace { yabaiFocusSpace(s) }
        throw NSError(domain: "GlidifyLiveDemo", code: 13, userInfo: [NSLocalizedDescriptionKey: "Could not bring Glidify main window onscreen"])
    }

    let axWin = getAXMainWindow(pid: app.processIdentifier)
    let origFrame = axWin.flatMap(readAXFrame)

    // Normalize window cleanly inside visible display bounds; restore everything in defer.
    if let screen = NSScreen.main, let axWin {
        let vf = screen.visibleFrame
        let targetW = min(1440.0, vf.width - 24.0)
        let targetH = min(900.0, vf.height - 24.0)
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let axTop = primaryH - vf.maxY + max(12.0, (vf.height - targetH) / 2.0)
        let axLeft = vf.minX + (vf.width - targetW) / 2.0
        setAXFrame(axWin, rect: CGRect(x: axLeft, y: axTop, width: targetW, height: targetH))
        usleep(350_000)
    }

    defer {
        if touchedPlayback, let st = origStatus {
            if !st.isPlaying { _ = runGlidifyCLI(["pause"]) }
            _ = runGlidifyCLI(["volume", "\(st.volume)"])
        }
        writeDefault(domain: glidifyBundleId, key: "fullScreenCircularVisualizer", args: ["-bool", origVizEnabled ? "true" : "false"])
        writeDefault(domain: glidifyBundleId, key: "fullScreenVisualizerStyle", args: ["-string", origVizStyle])
        // Explicitly reconcile sidebar state rather than blind toggle.
        let curSidebar = readBoolDefault(domain: glidifyBundleId, key: "windowSidebarVisible")
        if curSidebar != origSidebarVisible {
            clickMenuItem(menu: "View", item: "Show or Hide Sidebar")
            usleep(150_000)
        }
        if let axWin, let orig = origFrame {
            setAXFrame(axWin, rect: orig)
        }
        if switchedSpace, let s = origSpace {
            yabaiFocusSpace(s)
        }
    }

    guard let settledInfo = findWindowInfo(ownerName: "Glidify", titleContains: "Glidify", minWidth: 900) else {
        throw NSError(domain: "GlidifyLiveDemo", code: 14, userInfo: [NSLocalizedDescriptionKey: "Glidify window vanished after positioning"])
    }

    // Prepare clean starting state OFF-CAMERA:
    // 1) Close Ambient overlay if active.
    let closeOverlayPt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.968, y: settledInfo.rect.minY + settledInfo.rect.height * 0.045)
    postRawClick(closeOverlayPt)
    usleep(400_000)

    // 2) Optionally search & play track 1, then queue track 2 as "Play Next" using the live Search bar (sidebar shown so coordinates match).
    if prepareQueue {
        if !readBoolDefault(domain: glidifyBundleId, key: "windowSidebarVisible") {
            clickMenuItem(menu: "View", item: "Show or Hide Sidebar")
            usleep(450_000)
        }
        let searchBoxPt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.875, y: settledInfo.rect.minY + settledInfo.rect.height * 0.024)
        // Search track 1 and click first song row to play it.
        postRawClick(searchBoxPt)
        usleep(180_000)
        pasteIntoFocusedField(track1Query)
        usleep(2_000_000)
        let firstSongPt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.30, y: settledInfo.rect.minY + settledInfo.rect.height * 0.208)
        postRawClick(firstSongPt)
        usleep(1_400_000)
        // Verify track 1 started (poll up to 3.0s). Abort if wrong window stole focus.
        var matchedTrack1 = false
        for _ in 0 ..< 12 {
            if let st = readPlaybackStatus(), st.title.localizedCaseInsensitiveContains("Center Mass") || st.title.localizedCaseInsensitiveContains(track1Query.split(separator: " ").first.map(String.init) ?? "") {
                print("Queued track 1: \(st.artist) — \(st.title) (\(st.durationMs / 1000)s)")
                matchedTrack1 = true
                break
            }
            usleep(250_000)
        }
        if !matchedTrack1 {
            throw NSError(domain: "GlidifyLiveDemo", code: 16, userInfo: [NSLocalizedDescriptionKey: "Track 1 did not switch to '\(track1Query)' — keep Glidify focused during recording"])
        }
        // Search track 2 and open "..." menu on row 1 -> Down Arrow + Return picks "Play Next".
        postRawClick(searchBoxPt)
        usleep(180_000)
        pasteIntoFocusedField(track2Query)
        usleep(2_000_000)
        let secondMorePt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.7292, y: settledInfo.rect.minY + settledInfo.rect.height * 0.2079)
        postRawClick(secondMorePt)
        usleep(350_000)
        for keyCode: CGKeyCode in [125, 36] {
            let dn = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)
            let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
            dn?.post(tap: .cghidEventTap)
            usleep(40_000)
            up?.post(tap: .cghidEventTap)
            usleep(120_000)
        }
        usleep(500_000)
        // Clear the top-right Search field cleanly (Esc in case menu lingers -> focus -> Select All -> Delete -> clear button).
        for keyCode: CGKeyCode in [53] {
            let dn = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)
            let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
            dn?.post(tap: .cghidEventTap)
            usleep(35_000)
            up?.post(tap: .cghidEventTap)
        }
        usleep(200_000)
        let searchClearPt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.9776, y: settledInfo.rect.minY + settledInfo.rect.height * 0.0245)
        postRawClick(searchClearPt)
        usleep(180_000)
        postRawClick(searchBoxPt)
        usleep(150_000)
        clickMenuItem(menu: "Edit", item: "Select All")
        usleep(80_000)
        let delDn = CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: true)
        let delUp = CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: false)
        delDn?.post(tap: .cghidEventTap)
        usleep(35_000)
        delUp?.post(tap: .cghidEventTap)
        usleep(120_000)
        // Click neutral top-center area to drop search focus ring cleanly.
        postRawClick(CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.50, y: settledInfo.rect.minY + settledInfo.rect.height * 0.024))
        usleep(250_000)
    }

    // 3) Hide left sidebar.
    if readBoolDefault(domain: glidifyBundleId, key: "windowSidebarVisible") {
        clickMenuItem(menu: "View", item: "Show or Hide Sidebar")
        usleep(450_000)
    }

    // 4) Reset Albums scroll to top (y=0) off-camera so the hero cover, title, and Play/Shuffle buttons show cleanly.
    clickMenuItem(menu: "Navigate", item: "Albums")
    usleep(900_000)
    let scrollCenterPt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.42, y: settledInfo.rect.minY + settledInfo.rect.height * 0.45)
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: scrollCenterPt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(80_000)
    for _ in 0 ..< 14 {
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 180, wheel2: 0, wheel3: 0) {
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
            ev.post(tap: .cghidEventTap)
        }
        usleep(12_000)
    }
    usleep(300_000)

    // 5) Pre-select Radiohead (circle 4 in the collapsed artist strip) so Artists has a rich clean discography.
    clickMenuItem(menu: "Navigate", item: "Artists")
    usleep(1_400_000)
    let radioheadPt = CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.0290, y: settledInfo.rect.minY + settledInfo.rect.height * 0.3371)
    postRawClick(radioheadPt)
    usleep(2_400_000)
    // Reset Radiohead scroll to top (y=0) off-camera.
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: scrollCenterPt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(60_000)
    for _ in 0 ..< 12 {
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 180, wheel2: 0, wheel3: 0) {
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
            ev.post(tap: .cghidEventTap)
        }
        usleep(12_000)
    }
    usleep(200_000)

    // 6) Make sure circular visualizer starts ON in Aura mode (so we visibly turn Aura OFF on Tame Impala).
    let curVizOn = readBoolDefault(domain: glidifyBundleId, key: "fullScreenCircularVisualizer")
    let curVizStyle = readStringDefault(domain: glidifyBundleId, key: "fullScreenVisualizerStyle") ?? "bars"
    if !curVizOn || curVizStyle != "aura" {
        clickMenuItem(menu: "View", item: "Full-Screen Player")
        usleep(750_000)
        postRawClick(CGPoint(x: settledInfo.rect.minX + settledInfo.rect.width * 0.7185, y: settledInfo.rect.minY + settledInfo.rect.height * 0.0458))
        usleep(450_000)
        postRawClick(closeOverlayPt)
        usleep(450_000)
    }

    // 7) Navigate back to Startpage AND pre-position track 1 at target start time (default 0:48) with audible volume (NOT 0!).
    clickMenuItem(menu: "Navigate", item: "Startpage")
    usleep(500_000)
    if origStatus != nil {
        let vol = max(10, min(100, recordVolume))
        _ = runGlidifyCLI(["volume", "\(vol)"])
        touchedPlayback = true
        _ = runGlidifyCLI(["seek", "\(track1StartSec)"])
        usleep(350_000)
        // Verify playback is actually paused at track1StartSec so clicking Play in Full-Screen resumes (not pauses!).
        for _ in 0 ..< 5 {
            if let st = readPlaybackStatus(), !st.isPlaying { break }
            _ = runGlidifyCLI(["pause"])
            usleep(300_000)
        }
        if let st = readPlaybackStatus() {
            print("Pre-positioned track 1: \(st.artist) — \(st.title) playing=\(st.isPlaying) pos=\(st.positionMs)ms vol=\(st.volume)%")
        }
    }

    // Grab SCShareableContent display matching the main window.
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let display = content.displays.first(where: { $0.frame.intersects(settledInfo.rect) }) ?? content.displays.first else {
        throw NSError(domain: "GlidifyLiveDemo", code: 15, userInfo: [NSLocalizedDescriptionKey: "No active display found"])
    }

    let scale = Int(NSScreen.main?.backingScaleFactor ?? 2.0)
    let srcW = (Int(settledInfo.rect.width) / 2) * 2
    let srcH = (Int(settledInfo.rect.height) / 2) * 2
    let captureRect = CGRect(x: settledInfo.rect.minX, y: settledInfo.rect.minY, width: CGFloat(srcW), height: CGFloat(srcH))
    let pixelW = srcW * scale
    let pixelH = srcH * scale
    let fps = 60

    let filter = SCContentFilter(display: display, excludingWindows: [])
    let cfg = SCStreamConfiguration()
    cfg.sourceRect = CGRect(
        x: captureRect.minX - display.frame.minX,
        y: captureRect.minY - display.frame.minY,
        width: captureRect.width,
        height: captureRect.height,
    )
    cfg.width = pixelW
    cfg.height = pixelH
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
    cfg.queueDepth = 6
    cfg.showsCursor = false
    cfg.pixelFormat = kCVPixelFormatType_32BGRA

    let rawURL = outDir.appendingPathComponent("raw.mp4")
    let recorder = try StreamRecorder(outputURL: rawURL, width: pixelW, height: pixelH, fps: fps)
    try recorder.start()

    let stream = SCStream(filter: filter, configuration: cfg, delegate: recorder)
    try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "com.qupe.glidify.demo.sc"))
    try await stream.startCapture()

    for _ in 0 ..< 50 where recorder.firstFrameUptime == nil {
        usleep(20_000)
    }
    let originUptime = recorder.firstFrameUptime ?? ProcessInfo.processInfo.systemUptime

    print("Recording live Glidify window \(srcW)x\(srcH) (\(pixelW)x\(pixelH) @ \(fps)fps, vol=\(recordVolume)%, sidebar hidden, auto-hide cursor)...")
    let driver = LiveDriver(sourceRect: captureRect, originUptime: originUptime)

    // 1. Startpage (cursor hidden) — gentle zoom on Recently Played
    driver.wait(0.85)
    let z1Start = driver.now
    driver.wait(1.30)
    driver.addZoom(startT: z1Start, endT: driver.now, scale: 1.15, focusX: 0.36, focusY: 0.26)
    driver.wait(0.85)

    // 2. Albums (pre-scrolled to y=0, cursor hidden over empty hero header so no track row hovers!) + silky 120 Hz scroll
    clickMenuItem(menu: "Navigate", item: "Albums")
    driver.wait(1.25)
    driver.glide(to: driver.absPoint(0.62, 0.16), duration: 0.08, show: false)
    driver.smoothScroll(totalDy: -260, duration: 1.30)
    driver.wait(0.40)
    driver.smoothScroll(totalDy: 260, duration: 1.20)
    driver.wait(0.35)

    // 3. Artists (Radiohead preloaded at y=0, cursor hidden over empty hero header so no track row hovers!) + silky 120 Hz scroll
    clickMenuItem(menu: "Navigate", item: "Artists")
    driver.wait(1.35)
    driver.glide(to: driver.absPoint(0.62, 0.16), duration: 0.08, show: false)
    driver.smoothScroll(totalDy: -240, duration: 1.25)
    driver.wait(0.40)
    driver.smoothScroll(totalDy: 240, duration: 1.15)
    driver.wait(0.35)

    // 4. Full-Screen Ambient player — Center Mass (Twenty One Pilots) starting right at 0:48 with Aura already ON!
    clickMenuItem(menu: "View", item: "Full-Screen Player")
    driver.wait(0.85)
    // Pre-position mouse near Play while hidden, then fade in smoothly as it glides to Play.
    driver.glide(to: driver.absPoint(0.31, 0.72), duration: 0.04, show: false)
    driver.glide(to: driver.absPoint(0.2599, 0.7902), duration: 0.55, show: true)
    driver.wait(0.08)
    driver.click(label: "Play")
    driver.hideCursor(duration: 0.28)
    let z4Start = driver.now
    driver.wait(4.10)
    driver.addZoom(startT: z4Start + 0.35, endT: driver.now - 0.10, scale: 1.16, focusX: 0.52, focusY: 0.45)

    // 5. Real click on Next Track (>>) -> Tame Impala, immediately seek with cursor to 0:28, then turn Aura OFF!
    driver.glide(to: driver.absPoint(0.3150, 0.7902), duration: 0.52, show: true)
    driver.wait(0.10)
    driver.click(label: "Next Track")
    // Allow cover crossfade & metadata duration to update before clicking 0:28 on the seek bar.
    driver.wait(0.60)
    var track2DurSec = 465.587
    if let st = readPlaybackStatus() {
        if st.durationMs > 1000 { track2DurSec = Double(st.durationMs) / 1000.0 }
        print("Switched to track 2: \(st.artist) — \(st.title) (\(String(format: "%.1fs", track2DurSec)))")
    }
    let seekFrac = max(0.0, min(1.0, track2SeekSec / track2DurSec))
    let seekX = 0.1264 + seekFrac * (0.3931 - 0.1264)
    driver.glide(to: driver.absPoint(seekX, 0.7048), duration: 0.48, show: true)
    driver.wait(0.06)
    driver.click(label: "Seek 0:28", holdSeconds: 0.08)
    driver.wait(0.28)

    // Immediately click Aura visualizer toggle (top-right sparkles icon) to switch Aura OFF -> crisp rounded square.
    driver.glide(to: driver.absPoint(0.7185, 0.0458), duration: 0.72, show: true)
    driver.wait(0.08)
    driver.click(label: "Aura Off")
    driver.hideCursor(duration: 0.28)
    driver.wait(5.20)

    // Exit Ambient overlay cleanly so the user's app ends tidy.
    postRawClick(driver.absPoint(0.968, 0.045))
    usleep(250_000)

    try await stream.stopCapture()
    let realDuration = try await recorder.finish()
    print(String(format: "Captured raw.mp4 (%.2fs)", realDuration))

    let manifest = EventsManifest(
        sourceWidth: pixelW,
        sourceHeight: pixelH,
        fps: fps,
        duration: max(0.5, realDuration - 0.40), // trim the trailing close-button click cleanly
        cursor: driver.cursorSamples,
        clicks: driver.clicks,
        zooms: driver.zooms,
        captions: driver.captions,
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(manifest).write(to: outDir.appendingPathComponent("events.json"))
    print("Wrote events.json (\(manifest.clicks.count) clicks, \(manifest.cursor.count) cursor samples)")
}

// MARK: - Pure /unslop CoreGraphics + AVFoundation composer

private func rgb(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

private func sampleCursor(_ samples: [CursorSample], at t: Double) -> (x: Double, y: Double, alpha: Double) {
    guard let first = samples.first else { return (0.5, 0.5, 0.0) }
    if t <= first.t { return (first.x, first.y, first.alpha) }
    guard let last = samples.last else { return (first.x, first.y, first.alpha) }
    if t >= last.t { return (last.x, last.y, last.alpha) }

    var lo = 0
    var hi = samples.count - 1
    while lo + 1 < hi {
        let mid = (lo + hi) / 2
        if samples[mid].t <= t { lo = mid } else { hi = mid }
    }
    let a = samples[lo]
    let b = samples[hi]
    let dt = b.t - a.t
    let f = dt > 1e-6 ? max(0.0, min(1.0, (t - a.t) / dt)) : 0.0
    return (a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f, a.alpha + (b.alpha - a.alpha) * f)
}

private func sampleCursorSmooth(_ samples: [CursorSample], at t: Double) -> (x: Double, y: Double, alpha: Double) {
    // Light temporal smoothing eliminates micro-steps without lagging behind clicks.
    let offsets = [-0.030, -0.015, 0.0, 0.015, 0.030]
    let weights = [0.10, 0.20, 0.40, 0.20, 0.10]
    var sx = 0.0
    var sy = 0.0
    var sa = 0.0
    for (o, w) in zip(offsets, weights) {
        let pt = sampleCursor(samples, at: t + o)
        sx += pt.x * w
        sy += pt.y * w
        sa += pt.alpha * w
    }
    return (sx, sy, sa)
}

/// C1-continuous full-bleed crop rectangle in normalized top-left source coordinates.
/// Guaranteed inside [0, 1] x [0, 1] with zero conditional clamp kinks during motion.
private func sampleCropRect(_ zooms: [ZoomSegment], at t: Double) -> (x: Double, y: Double, w: Double, h: Double, scale: Double) {
    let easeInDur = 0.90
    let easeOutDur = 1.00
    var bestW = 1.0
    var bestH = 1.0
    var bestCx = 0.5
    var bestCy = 0.5

    for z in zooms {
        let s = max(1.0, min(1.26, z.scale))
        if s <= 1.001 { continue }
        let start = z.startT
        let holdEnd = max(start + easeInDur, z.endT)
        let end = holdEnd + easeOutDur
        if t < start || t > end { continue }

        let p: Double
        if t < start + easeInDur {
            p = cameraEase((t - start) / easeInDur)
        } else if t > holdEnd {
            p = 1.0 - cameraEase((t - holdEnd) / easeOutDur)
        } else {
            p = 1.0
        }

        let tw = 1.0 / s
        let th = 1.0 / s
        // Pre-clamp only the fixed destination; convex blend from (0.5, 0.5) stays strictly in-bounds.
        let tx = max(0.0, min(1.0 - tw, z.focusX - tw / 2.0))
        let ty = max(0.0, min(1.0 - th, z.focusY - th / 2.0))
        let tcx = tx + tw / 2.0
        let tcy = ty + th / 2.0

        bestW = 1.0 + (tw - 1.0) * p
        bestH = 1.0 + (th - 1.0) * p
        bestCx = 0.5 + (tcx - 0.5) * p
        bestCy = 0.5 + (tcy - 0.5) * p
        break
    }

    let x = bestCx - bestW / 2.0
    let y = bestCy - bestH / 2.0
    return (x, y, bestW, bestH, 1.0 / bestW)
}

private func drawArrowCursor(_ ctx: CGContext, tipX: CGFloat, tipY: CGFloat, scale: CGFloat, alpha: CGFloat) {
    if alpha <= 0.01 { return }
    // Note: CoreGraphics y-axis points UP; convert arrow offsets accordingly.
    let s = 26.0 * scale
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: 0))
    path.addLine(to: CGPoint(x: 0, y: -s * 0.78))
    path.addLine(to: CGPoint(x: s * 0.20, y: -s * 0.59))
    path.addLine(to: CGPoint(x: s * 0.34, y: -s * 0.88))
    path.addLine(to: CGPoint(x: s * 0.44, y: -s * 0.83))
    path.addLine(to: CGPoint(x: s * 0.30, y: -s * 0.54))
    path.addLine(to: CGPoint(x: s * 0.56, y: -s * 0.54))
    path.closeSubpath()

    ctx.saveGState()
    ctx.setAlpha(alpha)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.translateBy(x: tipX, y: tipY)
    ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 6, color: CGColor(gray: 0, alpha: 0.42))
    ctx.addPath(path)
    ctx.setFillColor(rgb(0x141415))
    ctx.fillPath()
    ctx.setShadow(offset: .zero, blur: 0, color: nil)
    ctx.addPath(path)
    ctx.setStrokeColor(rgb(0xEDEDED))
    ctx.setLineWidth(1.6)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

private func runCompose(rawURL: URL, eventsURL: URL, outURL: URL) async throws {
    let manifest = try JSONDecoder().decode(EventsManifest.self, from: Data(contentsOf: eventsURL))
    let asset = AVURLAsset(url: rawURL)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    guard let track = tracks.first else {
        throw NSError(domain: "GlidifyLiveDemo", code: 20, userInfo: [NSLocalizedDescriptionKey: "No video track in raw.mp4"])
    }

    let reader = try AVAssetReader(asset: asset)
    let readerOut = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA],
    )
    readerOut.alwaysCopiesSampleData = false
    guard reader.canAdd(readerOut) else {
        throw NSError(domain: "GlidifyLiveDemo", code: 21, userInfo: [NSLocalizedDescriptionKey: "Cannot add reader output"])
    }
    reader.add(readerOut)
    guard reader.startReading() else {
        throw reader.error ?? NSError(domain: "GlidifyLiveDemo", code: 22, userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetReader"])
    }

    // Exact native aspect ratio (full-bleed, zero black bars, zero captions, zero outro card).
    let aspect = Double(manifest.sourceWidth) / Double(manifest.sourceHeight)
    let W = 1600
    let H = (Int(round(Double(W) / aspect)) / 2) * 2
    let fps = 60

    try? FileManager.default.removeItem(at: outURL)
    let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
    let wInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: W,
        AVVideoHeightKey: H,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: 16_000_000,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ],
    ])
    wInput.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: wInput,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H,
        ],
    )
    writer.add(wInput)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ciCtx = CIContext(options: [.workingColorSpace: colorSpace])

    var currentSample = readerOut.copyNextSampleBuffer()
    var nextSample = readerOut.copyNextSampleBuffer()
    let firstPTS = currentSample.map { CMSampleBufferGetPresentationTimeStamp($0) } ?? .zero
    func sampleTime(_ s: CMSampleBuffer) -> Double {
        CMTimeGetSeconds(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(s), firstPTS))
    }

    let totalDur = manifest.duration
    let totalFrames = max(1, Int(ceil(totalDur * Double(fps))))
    print("Composing \(totalFrames) full-bleed frames (\(W)x\(H), \(String(format: "%.2fs", totalDur))) -> \(outURL.lastPathComponent)...")

    var lastCGImage: CGImage?
    let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    for frameIdx in 0 ..< totalFrames {
        let t = Double(frameIdx) / Double(fps)
        while let n = nextSample, sampleTime(n) <= t + 0.004 {
            currentSample = n
            nextSample = readerOut.copyNextSampleBuffer()
        }
        if let s = currentSample, let pb = CMSampleBufferGetImageBuffer(s) {
            let ci = CIImage(cvPixelBuffer: pb)
            lastCGImage = ciCtx.createCGImage(ci, from: ci.extent)
        }

        while !wInput.isReadyForMoreMediaData {
            usleep(2000)
        }
        var outPB: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &outPB)
        guard let pb = outPB else { continue }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pb),
            width: W,
            height: H,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: colorSpace,
            bitmapInfo: bitmapInfo,
        ) else { continue }

        guard let img = lastCGImage else { continue }

        // 1. Full-bleed C1-smooth dolly crop (zero background frame, zero clamp jumps).
        let crop = sampleCropRect(manifest.zooms, at: t)
        let drawW = Double(W) / crop.w
        let drawH = Double(H) / crop.h
        let drawX = -crop.x * drawW
        let cropYBottom = 1.0 - (crop.y + crop.h)
        let drawY = -cropYBottom * drawH

        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))

        // 2. Crisp neutral click ring (no glow, no color halo).
        for c in manifest.clicks {
            let dt = t - c.t
            if dt >= 0.0 && dt <= 0.30 {
                let p = easeOutCubic(dt / 0.30)
                let cx = CGFloat((c.x - crop.x) / crop.w * Double(W))
                let cy = CGFloat((1.0 - (c.y - crop.y) / crop.h) * Double(H))
                let radius = CGFloat(6.0 + p * 22.0)
                let alpha = CGFloat((1.0 - p) * 0.72)
                let ring = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                ctx.setStrokeColor(rgb(0xFFFFFF, alpha))
                ctx.setLineWidth(1.6)
                ctx.strokeEllipse(in: ring)
            }
        }

        // 3. Smooth vector macOS cursor mapped 1:1 into the cropped frame.
        let cp = sampleCursorSmooth(manifest.cursor, at: t)
        var pressScale: CGFloat = 1.0
        for c in manifest.clicks {
            let dt = t - c.t
            if dt >= 0.0 && dt <= 0.18 {
                let half = 0.065
                pressScale = dt < half
                    ? CGFloat(1.0 - 0.10 * (dt / half))
                    : CGFloat(0.90 + 0.10 * easeOutCubic((dt - half) / 0.115))
            }
        }
        let curX = CGFloat((cp.x - crop.x) / crop.w * Double(W))
        let curY = CGFloat((1.0 - (cp.y - crop.y) / crop.h) * Double(H))
        drawArrowCursor(ctx, tipX: curX, tipY: curY, scale: pressScale * 1.05, alpha: CGFloat(max(0.0, min(1.0, cp.alpha))))

        let pts = CMTime(value: Int64(frameIdx), timescale: CMTimeScale(fps))
        adaptor.append(pb, withPresentationTime: pts)
    }

    wInput.markAsFinished()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        writer.finishWriting { cont.resume() }
    }
    if writer.status == .failed {
        throw writer.error ?? NSError(domain: "GlidifyLiveDemo", code: 23, userInfo: [NSLocalizedDescriptionKey: "Composer writer failed"])
    }
    print("Composed master MP4 -> \(outURL.path)")
}

// MARK: - CLI entrypoint

@main
enum GlidifyLiveDemoMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let mode = args.first else {
            fputs("Usage: GlidifyLiveDemo record --out <dir> | compose --raw <mp4> --events <json> --out <mp4>\n", stderr)
            exit(2)
        }
        func flag(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }

        do {
            switch mode {
            case "record":
                guard let out = flag("--out") else { exit(2) }
                let prepareQueue = !args.contains("--keep-queue")
                let track1 = flag("--track1") ?? "Center Mass Twenty One Pilots"
                let track2 = flag("--track2") ?? "Let It Happen Tame Impala"
                let start1 = Int(flag("--track1-start") ?? "48") ?? 48
                let seek2 = Double(flag("--track2-seek") ?? "28") ?? 28.0
                let vol = Int(flag("--volume") ?? "65") ?? 65
                try await runRecord(
                    outDir: URL(fileURLWithPath: out),
                    prepareQueue: prepareQueue,
                    track1Query: track1,
                    track2Query: track2,
                    track1StartSec: start1,
                    track2SeekSec: seek2,
                    recordVolume: vol,
                )
            case "compose":
                guard let raw = flag("--raw"), let ev = flag("--events"), let out = flag("--out") else { exit(2) }
                try await runCompose(
                    rawURL: URL(fileURLWithPath: raw),
                    eventsURL: URL(fileURLWithPath: ev),
                    outURL: URL(fileURLWithPath: out),
                )
            default:
                fputs("Unknown subcommand: \(mode)\n", stderr)
                exit(2)
            }
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
