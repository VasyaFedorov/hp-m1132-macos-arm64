// SPDX-License-Identifier: GPL-2.0-or-later
//
// m1132-escl - eSCL (AirScan) scanner service for the USB-attached
// HP LaserJet Professional M1132 MFP. Native arm64, Apple frameworks only.
//
// It drives the scanner over USB and publishes it on this Mac as an eSCL
// scanner (_uscan._tcp), so NAPS2 (ESCL or Apple driver), Image Capture and
// Preview can use it without HP's Intel-only scanner module.
//
// USB protocol: "PROTOCOL.md" of https://github.com/F1f0mp4/m1132-scan
// (Filip Tarcala, MIT), derived from HP's macOS driver. This is an independent
// implementation of that description.
//
// Upstream: tema-mazy/apple-silicon-hp-mf1132, afc2b912cecb37fca99f67ee81e8f828f5456f41
// Modified 2026-12-12 for local-only operation and robust job handling.
//
// Build with build.sh.

import CoreGraphics
import dnssd
import Foundation
import IOKit
import IOUSBHost
import ImageIO
import Network

// MARK: - Constants

let usbVendor = 0x03F0, usbProduct = 0x042A
let magic: UInt32 = 0x4153_5001             // "ASP\x01"
let glassRight: UInt32 = 850                 // 1/100 inch, nominal 216 x 297 mm
let glassBottom: UInt32 = 1169
let resolutions: [UInt32] = [150, 300, 600, 1200]
let maxRawImageBytes = 420 * 1024 * 1024
let maxPendingImageBytes = 256 * 1024 * 1024
let makeAndModel = "HP LaserJet Professional M1132 MFP"
let serviceName = "HP LaserJet M1132 MFP (native)"
let scannerUUID = "4d313133-3200-4e61-7469-766561726d36"
let formats = ["image/jpeg", "application/pdf", "image/png"]

func log(_ s: String) {
    let t = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("\(t) \(s)\n".data(using: .utf8)!)
}

struct ScanError: Error, CustomStringConvertible { let description: String }

func be32(_ d: Data, _ off: Int) -> UInt32 {
    var v: UInt32 = 0
    for i in 0..<4 { v = v << 8 | UInt32(d[d.startIndex + off + i]) }
    return v
}

func appendBE32(_ d: inout Data, _ v: UInt32) {
    withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
}

/// 32-byte message header: magic, id, param1, param2, status, length, 0, 0.
func message(_ id: UInt32, length: UInt32 = 0) -> Data {
    var d = Data()
    for v in [magic, id, 0, 0, 0, length, 0, 0] { appendBE32(&d, v) }
    return d
}

// MARK: - USB transport

final class USBScanner {
    let iface: IOUSBHostInterface
    let pipeOut: IOUSBHostPipe
    let pipeIn: IOUSBHostPipe
    var buffered = Data()   // the IN pipe is a byte stream, keep surplus bytes

    init() throws {
        // The scan interface is the vendor-specific one (class/subclass/protocol FF/FF/FF).
        let match = IOUSBHostInterface.__createMatchingDictionary(
            withVendorID: NSNumber(value: usbVendor), productID: NSNumber(value: usbProduct),
            bcdDevice: nil, interfaceNumber: nil, configurationValue: nil,
            interfaceClass: 0xFF, interfaceSubclass: 0xFF, interfaceProtocol: 0xFF,
            speed: nil, productIDArray: nil).takeRetainedValue()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard service != 0 else { throw ScanError(description: "scanner not found (printer off or unplugged?)") }
        defer { IOObjectRelease(service) }
        iface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        var initialized = false
        let openedInterface = iface
        defer { if !initialized { openedInterface.destroy() } }

        // First bulk OUT and bulk IN endpoint of this interface (alternate setting 0).
        let number = iface.interfaceDescriptor.pointee.bInterfaceNumber
        let config = UnsafeRawPointer(iface.configurationDescriptor)
        let total = Int(iface.configurationDescriptor.pointee.wTotalLength)
        var off = 0, inInterface = false
        var outAddr: UInt8?, inAddr: UInt8?
        while off + 2 <= total {
            let len = Int(config.load(fromByteOffset: off, as: UInt8.self))
            let type = config.load(fromByteOffset: off + 1, as: UInt8.self)
            guard len >= 2, off + len <= total else { break }
            if type == 4 && len >= 4 {          // interface descriptor
                inInterface = config.load(fromByteOffset: off + 2, as: UInt8.self) == number
                    && config.load(fromByteOffset: off + 3, as: UInt8.self) == 0
            } else if type == 5 && len >= 4 && inInterface {   // endpoint descriptor
                let addr = config.load(fromByteOffset: off + 2, as: UInt8.self)
                if config.load(fromByteOffset: off + 3, as: UInt8.self) & 3 == 2 {   // bulk
                    if addr & 0x80 == 0 { outAddr = outAddr ?? addr } else { inAddr = inAddr ?? addr }
                }
            }
            off += len
        }
        guard let o = outAddr, let i = inAddr else { throw ScanError(description: "no bulk endpoints on the scan interface") }
        pipeOut = try iface.copyPipe(withAddress: Int(o))
        pipeIn = try iface.copyPipe(withAddress: Int(i))
        initialized = true
    }

    deinit { iface.destroy() }

    func send(_ d: Data) throws {
        var n = 0
        try pipeOut.__sendIORequest(with: NSMutableData(data: d), bytesTransferred: &n, completionTimeout: 5)
        guard n == d.count else { throw ScanError(description: "short USB write \(n)/\(d.count)") }
    }

    /// One bulk IN transfer, nil on timeout.
    private func transfer(timeout: TimeInterval) throws -> Data? {
        let buf = NSMutableData(length: 65536)!
        var n = 0
        do {
            try pipeIn.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: timeout)
        } catch let e as NSError where e.code == Int(kIOReturnTimeout) || e.code == Int(kIOReturnAborted) {
            return nil
        }
        return Data(bytes: buf.bytes, count: n)
    }

    func read(_ count: Int, timeout: TimeInterval = 60, poll: (() throws -> Void)? = nil) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while buffered.count < count {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw ScanError(description: "scanner timeout") }
            try poll?()
            if let c = try transfer(timeout: poll == nil ? left : min(left, 1)) { buffered.append(c) }
        }
        let out = Data(buffered.prefix(count))
        buffered.removeFirst(count)
        return out
    }

    /// Discard whatever arrives within `timeout`.
    func drain(timeout: TimeInterval) throws {
        buffered.removeAll()
        let deadline = Date().addingTimeInterval(timeout)
        while deadline.timeIntervalSinceNow > 0, try transfer(timeout: deadline.timeIntervalSinceNow) != nil {}
    }

    /// Send a command and read its 32-byte reply; returns (status, payload length).
    func command(_ id: UInt32, payload: Data = Data()) throws -> (status: UInt32, length: UInt32) {
        var d = message(id, length: UInt32(payload.count))
        d.append(payload)
        try send(d)
        let r = try read(32, timeout: 10)
        guard be32(r, 0) == magic, be32(r, 4) == id else { throw ScanError(description: "bad reply to command 0x\(String(id, radix: 16))") }
        return (be32(r, 16), be32(r, 20))
    }
}

// MARK: - Scan engine

enum ColorMode: String { case rgb = "RGB24", gray = "Grayscale8", bw = "BlackAndWhite1" }

struct ScanParams {
    var dpi: UInt32 = 300
    var mode = ColorMode.rgb
    var left: UInt32 = 0, top: UInt32 = 0             // 1/100 inch from the glass corner
    var width = glassRight, height = glassBottom
}

struct RawImage { var width: Int, height: Int, channels: Int, dpi: Int, pixels: Data }

final class CancelToken {
    private let lock = NSLock()
    private var requested = false

    var cancelled: Bool { lock.withLock { requested } }
    func cancel() { lock.withLock { requested = true } }
}


/// One flatbed scan. Session order as HP's driver: lock, reset defaults, read
/// back, edit resolution/window/colour, write, start, read the packet stream.
func scan(_ p: ScanParams, cancel: CancelToken) throws -> RawImage {
    let s = try USBScanner()

    try s.send(message(0x15))                        // fire-and-forget before the lock
    try s.drain(timeout: 1)
    var locked = false
    for _ in 0..<30 {
        guard !cancel.cancelled else { throw ScanError(description: "cancelled") }
        if try s.command(0x00).status == 0 { locked = true; break }
        Thread.sleep(forTimeInterval: 1)
    }
    guard locked else { throw ScanError(description: "scanner busy (lock refused)") }
    defer { _ = try? s.command(0x01) }               // unlock

    guard try s.command(0x08).status == 0 else { throw ScanError(description: "default settings refused") }
    let g = try s.command(0x06)
    guard g.status == 0, g.length == 100 else { throw ScanError(description: "cannot read settings") }
    let block = try s.read(100)
    var v = (0..<25).map { be32(block, $0 * 4) }
    log("USB scan bounds (1/100 in): left \(v[21]), top \(v[20]), right \(v[23]), bottom \(v[22])")

    // Fields: 3 resolution, 16-19 window top/left/bottom/right, 20-23 scannable
    // area, 24 colour type (1 colour, 0 grey; black & white is grey + threshold).
    // The firmware overstates the glass length, so clamp to the real glass.
    let maxRight = min(v[23], glassRight), maxBottom = min(v[22], glassBottom)
    guard v[21] < maxRight, v[20] < maxBottom else { throw ScanError(description: "invalid scanner bounds") }
    v[3] = p.dpi
    v[17] = min(v[21] + p.left, maxRight - 1)
    v[16] = min(v[20] + p.top, maxBottom - 1)
    v[19] = min(v[17] + max(p.width, 1), maxRight)
    v[18] = min(v[16] + max(p.height, 1), maxBottom)
    v[24] = p.mode == .rgb ? 1 : 0
    var newBlock = Data()
    for x in v { appendBE32(&newBlock, x) }
    guard try s.command(0x07, payload: newBlock).status == 0 else { throw ScanError(description: "scan settings refused") }

    let channels = p.mode == .rgb ? 3 : 1
    var width = Int(v[19] - v[17]) * Int(p.dpi) / 100
    let rows = Int(v[18] - v[16]) * Int(p.dpi) / 100
    let rawBytes = width * rows * channels
    guard rawBytes > 0, rawBytes <= maxRawImageBytes else {
        throw ScanError(description: "scan dimensions exceed the image buffer limit")
    }
    let maxStride = (Int(glassRight * p.dpi / 100) + 15) & ~15
    var pixels = Data(capacity: rawBytes)
    var carry = Data()
    var imageStride: Int?

    guard !cancel.cancelled else { throw ScanError(description: "cancelled") }
    var open = true, cancelSent = false
    var cancelDeadline: Date?
    defer {
        if open {                                     // error mid-scan: stop the head
            if !cancelSent { try? s.send(message(0x03)) }
            try? s.drain(timeout: 5)
        }
    }
    guard try s.command(0x02).status == 0 else { throw ScanError(description: "scan start refused") }

    func checkCancellation() throws {
        if cancel.cancelled && !cancelSent {
            try s.send(message(0x03))
            cancelSent = true
            cancelDeadline = Date().addingTimeInterval(10)
        }
        if let deadline = cancelDeadline, deadline.timeIntervalSinceNow <= 0 {
            throw ScanError(description: "scanner did not respond to cancellation")
        }
    }

    while true {
        try checkCancellation()
        let h = try s.read(32, poll: checkCancellation)
        guard be32(h, 0) == magic else { throw ScanError(description: "lost sync with the scanner") }
        let id = be32(h, 4)
        let len = Int(be32(h, 20))
        guard len <= 4 * 1024 * 1024 else { throw ScanError(description: "oversized scanner packet") }
        let body = len > 0 ? try s.read(len, poll: checkCancellation) : Data()

        switch id {
        case 0x05:                                    // image data: 24-byte data header + lines
            guard body.count >= 24 else { throw ScanError(description: "short image packet") }
            let type = be32(body, 0), stride = Int(be32(body, 20))
            guard stride > 0, stride <= maxStride, be32(body, 12) == 1,
                  (type == 10 && channels == 3) || (type == 6 && channels == 1) else {
                throw ScanError(description: "unexpected image data type \(type)")
            }
            if let imageStride {
                guard imageStride == stride else { throw ScanError(description: "row width changed mid-scan") }
            } else {
                imageStride = stride
                width = min(width, stride)            // firmware aligns rows to 16 pixels
            }
            carry.append(body.dropFirst(24))
            // Colour rows arrive as three lines of `stride` bytes in the order
            // B, R, G (not R, G, B: that shows up as a 120 degree hue shift);
            // grey as one line.
            let rowBytes = stride * channels
            let whole = carry.count / rowBytes
            let rowsToKeep = min(whole, rows - pixels.count / (width * channels))
            var out = [UInt8](repeating: 0, count: rowsToKeep * width * channels)
            carry.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                for y in 0..<rowsToKeep {
                    let base = y * rowBytes, dst = y * width * channels
                    for x in 0..<width {
                        for c in 0..<channels {
                            let line = channels == 3 ? (c + 1) % 3 : 0   // R<-line 1, G<-line 2, B<-line 0
                            out[dst + x * channels + c] = src[base + line * stride + x]
                        }
                    }
                }
            }
            pixels.append(contentsOf: out)
            carry.removeFirst(whole * rowBytes)
        case 0x18:                                    // e_NewScanPage needs an ack
            try s.send(message(0x18))
        case 0x0C:                                    // e_EndJob
            open = false
            guard !cancel.cancelled else { throw ScanError(description: "cancelled") }
            let got = pixels.count / (width * channels)
            // The USB window is quantized to hundredths of an inch. Allow at
            // most one such increment of rounding, and never a partial row.
            let rowTolerance = max(1, Int(p.dpi) / 100)
            guard carry.isEmpty, got > 0, got >= rows - rowTolerance else {
                throw ScanError(description: "incomplete image (\(got) of \(rows) rows)")
            }
            return RawImage(width: width, height: got, channels: channels, dpi: Int(p.dpi), pixels: pixels)
        case 0x04:                                    // e_AbortScanJob
            open = false
            throw ScanError(description: cancelSent ? "cancelled" : "scanner aborted the scan")
        case 0x09, 0x0A, 0x0B, 0x0D, 0x0E:            // job/sheet/page start and end
            break
        default:
            throw ScanError(description: "unexpected packet 0x\(String(id, radix: 16))")
        }
    }
}

// MARK: - Output formats

func cgImage(_ img: RawImage, mode: ColorMode, packed: Bool) throws -> CGImage {
    var pixels = img.pixels
    let bits = packed ? 1 : 8
    let stride = packed ? (img.width + 7) / 8 : img.width * img.channels
    if packed {
        var bitmap = Data(count: stride * img.height)
        bitmap.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            pixels.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                for y in 0..<img.height {
                    for x in 0..<img.width where src[y * img.width + x] >= 128 {
                        out[y * stride + x / 8] |= 0x80 >> (x % 8)
                    }
                }
            }
        }
        pixels = bitmap
    } else if mode == .bw {                           // JPEG requires 8-bit components
        pixels.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
            for i in 0..<b.count { b[i] = b[i] >= 128 ? 255 : 0 }
        }
    }
    let space = img.channels == 3 ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpaceCreateDeviceGray()
    guard let provider = CGDataProvider(data: pixels as CFData),
          let cg = CGImage(width: img.width, height: img.height, bitsPerComponent: bits, bitsPerPixel: bits * img.channels,
                           bytesPerRow: stride, space: space,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { throw ScanError(description: "cannot build image \(img.width)x\(img.height)") }
    return cg
}

func encode(_ cg: CGImage, uti: String, dpi: Int) throws -> Data {
    let out = NSMutableData()
    guard let dst = CGImageDestinationCreateWithData(out as CFMutableData, uti as CFString, 1, nil) else {
        throw ScanError(description: "no encoder for \(uti)")
    }
    let props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
                                  kCGImageDestinationLossyCompressionQuality: 0.9]
    CGImageDestinationAddImage(dst, cg, props as CFDictionary)
    guard CGImageDestinationFinalize(dst) else { throw ScanError(description: "\(uti) encoding failed") }
    return out as Data
}

/// Encode a scan as the eSCL document format the client asked for.
func document(_ img: RawImage, mode: ColorMode, format: String) throws -> (Data, String) {
    let cg = try cgImage(img, mode: mode, packed: mode == .bw && format != "image/jpeg")
    switch format {
    case "image/png":
        return (try encode(cg, uti: "public.png", dpi: img.dpi), format)
    case "application/pdf":
        let page: CGImage
        if mode == .bw {
            page = cg
        } else {
            // Embed the page as JPEG; CoreGraphics keeps the DCT data as is.
            let jpeg = try encode(cg, uti: "public.jpeg", dpi: img.dpi)
            guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw ScanError(description: "pdf page failed")
            }
            page = decoded
        }
        let out = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: Double(img.width) * 72 / Double(img.dpi),
                         height: Double(img.height) * 72 / Double(img.dpi))
        guard let consumer = CGDataConsumer(data: out as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw ScanError(description: "pdf failed") }
        ctx.beginPDFPage(nil)
        ctx.draw(page, in: box)
        ctx.endPDFPage()
        ctx.closePDF()
        return (out as Data, format)
    default:
        return (try encode(cg, uti: "public.jpeg", dpi: img.dpi), "image/jpeg")
    }
}

// MARK: - eSCL jobs

final class Job {
    let id = UUID().uuidString.lowercased()
    let params: ScanParams
    let format: String
    let cancel = CancelToken()
    let done = DispatchGroup()
    var state = "Processing"          // Processing, Completed, Aborted
    var result: (Data, String)?
    var downloading = false
    init(params: ScanParams, format: String) { self.params = params; self.format = format }
}

let jobsLock = NSLock()
var jobs: [String: Job] = [:]
var jobOrder: [String] = []
let scanQueue = DispatchQueue(label: "m1132-escl.scan")
var shuttingDown = false

func startJob(_ job: Job) -> Bool {
    jobsLock.lock()
    let pendingBytes = jobs.values.reduce(0) { $0 + ($1.result?.0.count ?? 0) }
    guard !shuttingDown, pendingBytes <= maxPendingImageBytes,
          !jobs.values.contains(where: { $0.state == "Processing" }) else {
        jobsLock.unlock()
        return false
    }
    job.done.enter()
    jobs[job.id] = job
    jobOrder.append(job.id)
    while jobOrder.count > 10 { jobs.removeValue(forKey: jobOrder.removeFirst()) }
    jobsLock.unlock()
    scanQueue.async { [job] in
        defer { job.done.leave() }
        let p = job.params
        log("job \(job.id): \(p.mode.rawValue) \(p.dpi) dpi, window \(p.left),\(p.top) \(p.width)x\(p.height)/100 in, \(job.format)")
        do {
            let img = try scan(p, cancel: job.cancel)
            let result = try document(img, mode: p.mode, format: job.format)
            jobsLock.withLock {
                if job.cancel.cancelled {
                    job.state = "Aborted"
                } else {
                    let retained = jobOrder.compactMap { jobs[$0] }.filter { $0.result != nil }
                    for oldJob in retained.dropLast() { oldJob.result = nil }
                    job.result = result
                    job.state = "Completed"
                }
            }
            log("job \(job.id): \(img.width)x\(img.height) px, \(result.0.count) bytes")
            // Forget unclaimed image data if a client disconnects unexpectedly.
            scanQueue.asyncAfter(deadline: .now() + .seconds(300)) { [weak job] in
                jobsLock.withLock { job?.result = nil }
            }
        } catch {
            log("job \(job.id): \(error)")
            jobsLock.lock(); job.state = "Aborted"; jobsLock.unlock()
        }
    }
    return true
}

// MARK: - eSCL XML

let xmlHead = """
<?xml version="1.0" encoding="UTF-8"?>
"""
let ns = "xmlns:scan=\"http://schemas.hp.com/imaging/escl/2011/05/03\" xmlns:pwg=\"http://www.pwg.org/schemas/2010/12/sm\""

func capabilitiesXML() -> String {
    let res = resolutions.map {
        "<scan:DiscreteResolution><scan:XResolution>\($0)</scan:XResolution><scan:YResolution>\($0)</scan:YResolution></scan:DiscreteResolution>"
    }.joined()
    let fmt = formats.map { "<pwg:DocumentFormat>\($0)</pwg:DocumentFormat>" }.joined()
        + formats.map { "<scan:DocumentFormatExt>\($0)</scan:DocumentFormatExt>" }.joined()
    return xmlHead + """
    <scan:ScannerCapabilities \(ns)>
    <pwg:Version>2.63</pwg:Version>
    <pwg:MakeAndModel>\(makeAndModel)</pwg:MakeAndModel>
    <scan:UUID>\(scannerUUID)</scan:UUID>
    <scan:Platen><scan:PlatenInputCaps>
    <scan:MinWidth>16</scan:MinWidth><scan:MaxWidth>\(glassRight * 3)</scan:MaxWidth>
    <scan:MinHeight>16</scan:MinHeight><scan:MaxHeight>\(glassBottom * 3)</scan:MaxHeight>
    <scan:MaxScanRegions>1</scan:MaxScanRegions>
    <scan:SettingProfiles><scan:SettingProfile>
    <scan:ColorModes><scan:ColorMode>RGB24</scan:ColorMode><scan:ColorMode>Grayscale8</scan:ColorMode><scan:ColorMode>BlackAndWhite1</scan:ColorMode></scan:ColorModes>
    <scan:DocumentFormats>\(fmt)</scan:DocumentFormats>
    <scan:SupportedResolutions><scan:DiscreteResolutions>\(res)</scan:DiscreteResolutions></scan:SupportedResolutions>
    <scan:ColorSpaces><scan:ColorSpace>sRGB</scan:ColorSpace></scan:ColorSpaces>
    </scan:SettingProfile></scan:SettingProfiles>
    <scan:SupportedIntents><scan:Intent>Document</scan:Intent><scan:Intent>TextAndGraphic</scan:Intent><scan:Intent>Photo</scan:Intent><scan:Intent>Preview</scan:Intent></scan:SupportedIntents>
    <scan:MaxOpticalXResolution>\(resolutions.last!)</scan:MaxOpticalXResolution><scan:MaxOpticalYResolution>\(resolutions.last!)</scan:MaxOpticalYResolution>
    </scan:PlatenInputCaps></scan:Platen>
    </scan:ScannerCapabilities>
    """
}

func statusXML() -> String {
    jobsLock.lock(); defer { jobsLock.unlock() }
    let busy = jobs.values.contains { $0.state == "Processing" }
    let list = jobOrder.compactMap { jobs[$0] }.map { j in
        "<scan:JobInfo><pwg:JobUri>/eSCL/ScanJobs/\(j.id)</pwg:JobUri><pwg:JobUuid>\(j.id)</pwg:JobUuid>"
            + "<scan:Age>0</scan:Age><pwg:ImagesCompleted>\(j.state == "Completed" ? 1 : 0)</pwg:ImagesCompleted>"
            + "<pwg:ImagesToTransfer>\(j.result != nil ? 1 : 0)</pwg:ImagesToTransfer>"
            + "<pwg:JobState>\(j.state)</pwg:JobState></scan:JobInfo>"
    }.joined()
    return xmlHead + """
    <scan:ScannerStatus \(ns)><pwg:Version>2.63</pwg:Version><pwg:State>\(busy ? "Processing" : "Idle")</pwg:State><scan:Jobs>\(list)</scan:Jobs></scan:ScannerStatus>
    """
}

/// Collects the text of ScanSettings elements by local name (namespaces stripped).
final class SettingsParser: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]
    var root: String?
    private var text = ""
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if root == nil { root = name }
        text = ""
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { text += s }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty && values[name] == nil { values[name] = t }
        text = ""
    }
}

func parseScanSettings(_ body: Data) -> (ScanParams, String)? {
    let delegate = SettingsParser()
    let parser = XMLParser(data: body)
    parser.shouldProcessNamespaces = true
    parser.delegate = delegate
    parser.shouldResolveExternalEntities = false
    guard parser.parse(), delegate.root == "ScanSettings" else { return nil }
    let v = delegate.values
    var p = ScanParams()
    if let mode = v["ColorMode"] {
        guard let requested = ColorMode(rawValue: mode) else { return nil }
        p.mode = requested
    }
    if let resolution = v["XResolution"] ?? v["YResolution"] {
        guard let requested = UInt32(resolution), requested > 0 else { return nil }
        if let y = v["YResolution"], UInt32(y) != requested { return nil }
        p.dpi = resolutions.min { abs(Int($0) - Int(requested)) < abs(Int($1) - Int(requested)) }!
    }
    // Region is in 1/300 inch; the scanner works in 1/100 inch.
    func hundredths(_ key: String, defaultValue: UInt32) -> UInt32? {
        guard let value = v[key] else { return defaultValue }
        return UInt32(value).map { $0 / 3 }
    }
    guard let left = hundredths("XOffset", defaultValue: 0),
          let top = hundredths("YOffset", defaultValue: 0),
          let width = hundredths("Width", defaultValue: glassRight),
          let height = hundredths("Height", defaultValue: glassBottom),
          left < glassRight, top < glassBottom, width > 0, height > 0 else { return nil }
    p.left = left
    p.top = top
    p.width = width
    p.height = height
    let format = v["DocumentFormatExt"] ?? v["DocumentFormat"] ?? "image/jpeg"
    guard formats.contains(format) else { return nil }
    return (p, format)
}

// MARK: - HTTP server

struct Request { let method: String, path: String, headers: [String: String], body: Data }

func respond(_ c: NWConnection, _ code: Int, _ reason: String, type: String? = nil,
             body: Data = Data(), extra: [String: String] = [:],
             sent: ((Bool) -> Void)? = nil) {
    var head = "HTTP/1.1 \(code) \(reason)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
    if let t = type { head += "Content-Type: \(t)\r\n" }
    for (k, v) in extra { head += "\(k): \(v)\r\n" }
    let deadline = DispatchWorkItem { [weak c] in c?.cancel() }
    connectionQueue.asyncAfter(deadline: .now() + .seconds(30), execute: deadline)
    let finish: (NWError?) -> Void = { error in
        deadline.cancel()
        sent?(error == nil)
        c.cancel()
    }
    c.send(content: Data((head + "\r\n").utf8), completion: .contentProcessed { error in
        if error != nil || body.isEmpty {
            finish(error)
        } else {
            c.send(content: body, completion: .contentProcessed(finish))
        }
    })
}

func handle(_ r: Request, _ c: NWConnection) {
    let host = r.headers["host"]?.lowercased()
    let allowedHosts = ["127.0.0.1", "localhost", "localhost."]
    guard let host, allowedHosts.contains(where: { host == $0 || host == "\($0):\(port)" }),
          r.headers["origin"] == nil else { return respond(c, 403, "Forbidden") }
    let xml = "text/xml"
    let parts = r.path.split(separator: "/").map(String.init)   // ["eSCL", ...]
    guard parts.first == "eSCL" else { return respond(c, 404, "Not Found") }
    switch (r.method, Array(parts.dropFirst())) {
    case ("GET", ["ScannerCapabilities"]):
        respond(c, 200, "OK", type: xml, body: capabilitiesXML().data(using: .utf8)!)
    case ("GET", ["ScannerStatus"]):
        respond(c, 200, "OK", type: xml, body: statusXML().data(using: .utf8)!)
    case ("POST", ["ScanJobs"]):
        let contentType = r.headers["content-type"]?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard let contentType, ["text/xml", "application/xml", "application/escl+xml"].contains(contentType)
        else { return respond(c, 415, "Unsupported Media Type") }
        guard let (params, format) = parseScanSettings(r.body) else { return respond(c, 400, "Bad Request") }
        let job = Job(params: params, format: format)
        guard startJob(job) else { return respond(c, 503, "Service Unavailable") }
        respond(c, 201, "Created", extra: ["Location": "http://\(host)/eSCL/ScanJobs/\(job.id)"])
    case ("GET", let p) where p.count == 3 && p[0] == "ScanJobs" && p[2] == "NextDocument":
        jobsLock.lock(); let job = jobs[p[1]]; jobsLock.unlock()
        guard let job = job else { return respond(c, 404, "Not Found") }
        job.done.notify(queue: .global()) {
            let ready = jobsLock.withLock {
                guard !job.downloading, let result = job.result else { return nil as (Data, String)? }
                job.downloading = true
                return result
            }
            guard let (data, type) = ready else { return respond(c, 404, "Not Found") }
            respond(c, 200, "OK", type: type, body: data) { sent in
                jobsLock.withLock {
                    if sent { job.result = nil }
                    job.downloading = false
                }
            }
        }
    case ("DELETE", let p) where p.count == 2 && p[0] == "ScanJobs":
        jobsLock.lock(); let job = jobs[p[1]]; jobsLock.unlock()
        guard let job = job else { return respond(c, 404, "Not Found") }
        jobsLock.withLock {
            job.cancel.cancel()
            job.result = nil
        }
        respond(c, 200, "OK")
    default:
        respond(c, 404, "Not Found")
    }
}

func receive(_ c: NWConnection, _ buf: Data, deadline: DispatchWorkItem) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, complete, error in
        var buf = buf
        if let d = data { buf.append(d) }
        if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
            guard end.lowerBound <= 8192 else {
                deadline.cancel()
                return respond(c, 431, "Request Header Fields Too Large")
            }
            let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ").map(String.init)
            var headers: [String: String] = [:]
            for l in lines.dropFirst() {
                guard let i = l.firstIndex(of: ":"), i != l.startIndex else {
                    deadline.cancel()
                    return respond(c, 400, "Bad Request")
                }
                let key = l[..<i].lowercased()
                guard !key.contains(where: { $0.isWhitespace }), headers[key] == nil else {
                    deadline.cancel()
                    return respond(c, 400, "Bad Request")
                }
                headers[key] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
            guard first.count == 3, first[1].hasPrefix("/"), headers["transfer-encoding"] == nil,
                  let length = Int(headers["content-length"] ?? "0"), length >= 0 else {
                deadline.cancel()
                return respond(c, 400, "Bad Request")
            }
            guard length <= 32768 else {
                deadline.cancel()
                return respond(c, 413, "Content Too Large")
            }
            let body = buf[end.upperBound...]
            if body.count >= length {
                deadline.cancel()
                let path = first[1].components(separatedBy: "?")[0]
                return handle(Request(method: first[0], path: path, headers: headers, body: Data(body.prefix(length))), c)
            }
        } else if buf.count > 8192 {
            deadline.cancel()
            return respond(c, 431, "Request Header Fields Too Large")
        }
        if complete || error != nil {
            deadline.cancel()
            c.cancel()
            return
        }
        receive(c, buf, deadline: deadline)
    }
}

// MARK: - Main

func usage() {
    FileHandle.standardError.write(Data("usage: m1132-escl [--port N] [--no-bonjour]\n".utf8))
}

var port: UInt16 = 18132
var bonjour = true
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    switch a {
    case "--port":
        guard let value = args.next().flatMap(UInt16.init), value > 0 else { usage(); exit(2) }
        port = value
    case "--no-bonjour": bonjour = false
    case "--help": usage(); exit(0)
    default:
        usage(); exit(2)
    }
}

var registration: DNSServiceRef?

func registerBonjour() {
    let attributes = [
        "txtvers=1", "vers=2.63", "rs=eSCL", "ty=\(makeAndModel)", "UUID=\(scannerUUID)",
        "pdl=\(formats.joined(separator: ","))", "cs=color,grayscale,binary", "is=platen", "duplex=F",
    ]
    let record = attributes.reduce(into: Data()) { data, entry in
        data.append(UInt8(entry.utf8.count))
        data.append(contentsOf: entry.utf8)
    }
    let result = record.withUnsafeBytes { bytes in
        DNSServiceRegister(&registration, 0, kDNSServiceInterfaceIndexLocalOnly, serviceName, "_uscan._tcp",
                           "local.", "localhost.", port.bigEndian, UInt16(bytes.count), bytes.baseAddress,
                           { _, _, error, _, _, _, _ in
                               if error == 0 { log("Bonjour _uscan._tcp registered locally") }
                               else { log("Bonjour registration failed: \(error)") }
                           }, nil)
    }
    guard result == 0, let reference = registration else {
        log("Bonjour registration failed: \(result)")
        return
    }
    let queueResult = DNSServiceSetDispatchQueue(reference, .main)
    if queueResult != 0 {
        log("Bonjour dispatch setup failed: \(queueResult)")
        DNSServiceRefDeallocate(reference)
        registration = nil
    }
}

let connectionQueue = DispatchQueue(label: "m1132-escl.http", attributes: .concurrent)
let listenPort = NWEndpoint.Port(rawValue: port)!
let listener: NWListener
do {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: listenPort)
    parameters.requiredInterfaceType = .loopback
    listener = try NWListener(using: parameters)
} catch {
    log("cannot create loopback listener: \(error)")
    exit(1)
}
listener.newConnectionHandler = { c in
    c.start(queue: connectionQueue)
    let deadline = DispatchWorkItem { [weak c] in c?.cancel() }
    connectionQueue.asyncAfter(deadline: .now() + .seconds(10), execute: deadline)
    receive(c, Data(), deadline: deadline)
}
listener.stateUpdateHandler = { state in
    switch state {
    case .ready:
        log("eSCL listening on 127.0.0.1:\(port) (loopback only)")
        if bonjour && registration == nil { registerBonjour() }
    case .failed(let e):
        log("listener failed: \(e)")
        exit(1)
    default: break
    }
}

func stopService() {
    jobsLock.lock()
    guard !shuttingDown else { jobsLock.unlock(); return }
    shuttingDown = true
    let active = jobs.values.first { $0.state == "Processing" }
    active?.cancel.cancel()
    jobsLock.unlock()
    listener.cancel()
    if let reference = registration { DNSServiceRefDeallocate(reference) }
    registration = nil
    if let active {
        active.done.notify(queue: .main) { exit(0) }
    } else {
        exit(0)
    }
}

let terminationSignals = [SIGTERM, SIGINT].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler(handler: stopService)
    source.resume()
    return source
}
listener.start(queue: .main)
dispatchMain()
