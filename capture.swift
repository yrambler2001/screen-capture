#!/usr/bin/env swift
import Foundation
import ScreenCaptureKit
import CoreMedia
import Cocoa
import VideoToolbox

// MARK: - Logging
let logFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
func logMessage(_ message: String) {
    let line = "[\(logFormatter.string(from: Date()))] \(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

// MARK: - Display identity (stable across reconnects)
struct DisplayKey: Hashable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    // Fallback when vendor/model/serial all 0 (virtual displays etc.)
    let fallbackID: CGDirectDisplayID
    let fallbackOriginX: Int

    static func from(_ d: SCDisplay) -> DisplayKey {
        let v = CGDisplayVendorNumber(d.displayID)
        let m = CGDisplayModelNumber(d.displayID)
        let s = CGDisplaySerialNumber(d.displayID)
        return DisplayKey(
            vendor: v, model: m, serial: s,
            fallbackID: d.displayID,
            fallbackOriginX: Int(d.frame.minX)
        )
    }

    // Equality treats vendor/model/serial as authoritative when non-zero,
    // otherwise falls back to displayID + originX.
    static func == (lhs: DisplayKey, rhs: DisplayKey) -> Bool {
        if lhs.vendor != 0 || lhs.model != 0 || lhs.serial != 0 ||
           rhs.vendor != 0 || rhs.model != 0 || rhs.serial != 0 {
            return lhs.vendor == rhs.vendor &&
                   lhs.model == rhs.model &&
                   lhs.serial == rhs.serial
        }
        return lhs.fallbackID == rhs.fallbackID &&
               lhs.fallbackOriginX == rhs.fallbackOriginX
    }

    func hash(into hasher: inout Hasher) {
        if vendor != 0 || model != 0 || serial != 0 {
            hasher.combine(vendor); hasher.combine(model); hasher.combine(serial)
        } else {
            hasher.combine(fallbackID); hasher.combine(fallbackOriginX)
        }
    }
}

// MARK: - Frame storage (keyed by stable DisplayKey)
final class MultiFrameManager {
    private var lock = os_unfair_lock_s()
    private var images: [DisplayKey: CGImage] = [:]

    func update(image: CGImage, for key: DisplayKey) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        images[key] = image
    }
    func snapshot() -> [DisplayKey: CGImage] {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return images
    }
    func remove(key: DisplayKey) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        images.removeValue(forKey: key)
    }
}

// MARK: - Stream output + delegate (so we hear about errors)
final class StreamHandler: NSObject, SCStreamOutput, SCStreamDelegate {
    let key: DisplayKey
    private weak var manager: MultiFrameManager?
    var onStop: ((DisplayKey, Error?) -> Void)?

    init(key: DisplayKey, manager: MultiFrameManager) {
        self.key = key
        self.manager = manager
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(imageBuffer, options: nil, imageOut: &cgImage)
        if status == noErr, let img = cgImage {
            manager?.update(image: img, for: key)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        logMessage("Stream stopped with error for \(key): \(error.localizedDescription)")
        onStop?(key, error)
    }
}

// MARK: - Layout slot (frozen at startup)
struct DisplaySlot {
    let key: DisplayKey
    let originX: Int
    let width: Int
    let height: Int
}

enum Mode { case uninitialized, externalOnly, internalOnly }

// MARK: - Globals (only mutated on the main actor)
@MainActor final class CaptureApp {
    static let shared = CaptureApp()

    let manager = MultiFrameManager()
    var activeStreams: [DisplayKey: SCStream] = [:]
    var handlers: [DisplayKey: StreamHandler] = [:]
    var slots: [DisplaySlot] = []
    var canvasWidth = 0
    var canvasHeight = 0
    var mode: Mode = .uninitialized
    var initialized = false
    var initializing = false
    var reconciling = false
    var stdoutBroken = false

    // Wrap SCShareableContent with a timeout (it can hang).
// Add to CaptureApp:
var streamFailures: [DisplayKey: (count: Int, nextAttempt: Date)] = [:]

func currentDisplays(timeoutSeconds: TimeInterval = 5.0) async -> [SCDisplay]? {
    // Use withTaskGroup so timeout is reliable
    return await withTaskGroup(of: [SCDisplay]?.self) { group in
        group.addTask {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                return content.displays
            } catch {
                logMessage("SCShareableContent error: \(error)")
                return nil
            }
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            return nil  // sentinel for timeout
        }
        let result = await group.next() ?? nil
        group.cancelAll()
        return result
    }
}

// Replace startStream to add backoff:
func startStream(for display: SCDisplay) async {
    let key = DisplayKey.from(display)
    if activeStreams[key] != nil { return }

    // Backoff check
    if let f = streamFailures[key], Date() < f.nextAttempt {
        return  // wait until backoff expires
    }

    do {
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 2, timescale: 1)
        config.showsCursor = true
        config.queueDepth = 5

        let handler = StreamHandler(key: key, manager: manager)

        // Capture stream identity in closure to avoid race
        let createdStream = SCStream(filter: filter, configuration: config, delegate: handler)
        handler.onStop = { [weak self] k, _ in
            Task { @MainActor in
                guard let self = self else { return }
                // Only remove if this is still the active stream
                if let cur = self.activeStreams[k], cur === createdStream {
                    self.activeStreams.removeValue(forKey: k)
                    self.handlers.removeValue(forKey: k)
                    self.manager.remove(key: k)

                    // Bump backoff
                    let prev = self.streamFailures[k]?.count ?? 0
                    let next = min(prev + 1, 6)
                    let delay = TimeInterval([1, 2, 5, 10, 30, 60, 120][next - 1 < 0 ? 0 : next - 1])
                    self.streamFailures[k] = (count: next, nextAttempt: Date().addingTimeInterval(delay))
                    logMessage("Stream \(k) failed; backoff \(delay)s")
                }
            }
        }
        try createdStream.addStreamOutput(handler, type: .screen,
                                          sampleHandlerQueue: DispatchQueue.global(qos: .userInteractive))
        try await createdStream.startCapture()
        activeStreams[key] = createdStream
        handlers[key] = handler
        // Reset backoff on success
        streamFailures.removeValue(forKey: key)
        logMessage("Started stream for display \(display.displayID) (\(display.width)x\(display.height))")
    } catch {
        logMessage("Failed to start stream for display \(display.displayID): \(error)")
        let prev = streamFailures[key]?.count ?? 0
        let next = min(prev + 1, 6)
        let delays: [TimeInterval] = [1, 2, 5, 10, 30, 60, 120]
        let delay = delays[min(next, delays.count - 1)]
        streamFailures[key] = (count: next, nextAttempt: Date().addingTimeInterval(delay))
    }
}

    func externals(_ all: [SCDisplay]) -> [SCDisplay] {
        all.filter { CGDisplayIsBuiltin($0.displayID) == 0 }
           .sorted { $0.frame.minX < $1.frame.minX }
    }
    func internals(_ all: [SCDisplay]) -> [SCDisplay] {
        all.filter { CGDisplayIsBuiltin($0.displayID) != 0 }
    }


    func stopStream(key: DisplayKey) async {
        guard let stream = activeStreams[key] else { return }
        activeStreams.removeValue(forKey: key)
        handlers.removeValue(forKey: key)
        do { try await stream.stopCapture() } catch {
            logMessage("stopCapture error for \(key): \(error)")
        }
        manager.remove(key: key)
        logMessage("Stopped stream for \(key)")
    }

    func initializeIfPossible() async {
        guard !initialized, !initializing else { return }
        initializing = true
        defer { initializing = false }

        guard let all = await currentDisplays() else { return }
        let ext = externals(all)

        if !ext.isEmpty {
            mode = .externalOnly
            var x = 0, maxH = 0
            for d in ext {
                let key = DisplayKey.from(d)
                slots.append(DisplaySlot(key: key, originX: x, width: d.width, height: d.height))
                x += d.width
                maxH = max(maxH, d.height)
            }
            canvasWidth = x
            canvasHeight = maxH
            for d in ext { await startStream(for: d) }
            initialized = true
            logMessage("Initialized EXTERNAL-ONLY: \(slots.count) display(s), canvas \(canvasWidth)x\(canvasHeight)")
            return
        }

        let int = internals(all)
        if let d = int.first {
            mode = .internalOnly
            let key = DisplayKey.from(d)
            slots.append(DisplaySlot(key: key, originX: 0, width: d.width, height: d.height))
            canvasWidth = d.width
            canvasHeight = d.height
            await startStream(for: d)
            initialized = true
            logMessage("Initialized INTERNAL-ONLY: canvas \(canvasWidth)x\(canvasHeight)")
            return
        }
        logMessage("No displays available yet, will retry...")
    }

    func reconcile() async {
        guard !reconciling else { return }
        reconciling = true
        defer { reconciling = false }

        if !initialized {
            await initializeIfPossible()
            return
        }
        guard let all = await currentDisplays() else { return }

        let visible: [SCDisplay]
        switch mode {
        case .externalOnly: visible = externals(all)
        case .internalOnly: visible = internals(all)
        case .uninitialized: return
        }

        let visibleByKey = Dictionary(uniqueKeysWithValues: visible.map { (DisplayKey.from($0), $0) })
        let slotKeys = Set(slots.map { $0.key })

        // Stop any active stream whose key isn't in our slot set (shouldn't happen normally)
        for key in Array(activeStreams.keys) where !slotKeys.contains(key) {
            await stopStream(key: key)
        }
        // Stop streams for slot keys whose displays disappeared
        for key in Array(activeStreams.keys) where visibleByKey[key] == nil {
            await stopStream(key: key)
        }
        // Start streams for slot keys that reappeared
        for key in slotKeys where activeStreams[key] == nil {
            if let d = visibleByKey[key] { await startStream(for: d) }
        }
    }

    func composeAndEmit() {
        guard initialized, !slots.isEmpty, canvasWidth > 0, canvasHeight > 0 else {
            logMessage("Waiting for displays before producing frames...")
            return
        }
        if stdoutBroken { return }

        let images = manager.snapshot()
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: nil, width: canvasWidth, height: canvasHeight,
            bitsPerComponent: 8, bytesPerRow: canvasWidth * 4,
            space: colorSpace, bitmapInfo: bitmapInfo) else {
            logMessage("CGContext creation failed (\(canvasWidth)x\(canvasHeight))")
            return
        }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

        for slot in slots {
            guard let img = images[slot.key] else { continue } // stays black
            if img.width == slot.width && img.height == slot.height {
                context.draw(img, in: CGRect(x: slot.originX, y: 0, width: slot.width, height: slot.height))
            } else {
                let imgAspect = CGFloat(img.width) / CGFloat(img.height)
                let slotAspect = CGFloat(slot.width) / CGFloat(slot.height)
                var rect = CGRect(x: slot.originX, y: 0, width: slot.width, height: slot.height)
                if imgAspect > slotAspect {
                    let h = CGFloat(slot.width) / imgAspect
                    rect = CGRect(x: CGFloat(slot.originX),
                                  y: (CGFloat(slot.height) - h) / 2,
                                  width: CGFloat(slot.width), height: h)
                } else {
                    let w = CGFloat(slot.height) * imgAspect
                    rect = CGRect(x: CGFloat(slot.originX) + (CGFloat(slot.width) - w) / 2,
                                  y: 0, width: w, height: CGFloat(slot.height))
                }
                context.draw(img, in: rect)
            }
        }

        guard let merged = context.makeImage() else {
            logMessage("makeImage failed"); return
        }
        let bitmap = NSBitmapImageRep(cgImage: merged)
        let props: [NSBitmapImageRep.PropertyKey: Any] = [.compressionFactor: NSNumber(value: 1.0)]
        guard let jpegData = bitmap.representation(using: .jpeg, properties: props) else { return }

        // Use POSIX write() so EPIPE doesn't crash us with SIGPIPE.
        jpegData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var ptr = base
            while remaining > 0 {
                let n = Darwin.write(1, ptr, remaining)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EPIPE {
                        logMessage("stdout EPIPE (ffmpeg gone). Exiting so supervisor restarts.")
                        stdoutBroken = true
                        // Exit cleanly so supervisor restarts the whole pipeline.
                        Darwin.exit(0)
                    }
                    logMessage("write() error: \(err)")
                    return
                }
                remaining -= n
                ptr = ptr.advanced(by: n)
            }
        }
    }

    func shutdown() async {
        logMessage("Shutdown: stopping \(activeStreams.count) stream(s)")
        for key in Array(activeStreams.keys) { await stopStream(key: key) }
        // Close stdout so ffmpeg sees EOF and finalizes mp4
        close(1)
        Darwin.exit(0)
    }
}

// Ignore SIGPIPE; we handle EPIPE manually.
signal(SIGPIPE, SIG_IGN)

// Set up signal sources for graceful shutdown.
signal(SIGTERM, SIG_IGN)
signal(SIGINT,  SIG_IGN)
let sigtermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
let sigintSrc  = DispatchSource.makeSignalSource(signal: SIGINT,  queue: .main)
let handleSig: () -> Void = {
    Task { @MainActor in await CaptureApp.shared.shutdown() }
}
sigtermSrc.setEventHandler(handler: handleSig); sigtermSrc.resume()
sigintSrc.setEventHandler(handler: handleSig);  sigintSrc.resume()

// Initial init kick-off
Task { @MainActor in
    logMessage("capture.swift starting up")
    await CaptureApp.shared.initializeIfPossible()
}

// Reconcile every 3s
let reconcileTimer = Timer(timeInterval: 3.0, repeats: true) { _ in
    Task { @MainActor in await CaptureApp.shared.reconcile() }
}
RunLoop.main.add(reconcileTimer, forMode: .common)

// Emit a frame every 5s
let frameTimer = Timer(timeInterval: 5.0, repeats: true) { _ in
    Task { @MainActor in CaptureApp.shared.composeAndEmit() }
}
RunLoop.main.add(frameTimer, forMode: .common)

RunLoop.main.run()
