import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum ScanColor: String, CaseIterable, Identifiable {
    case color = "RGB24"
    case gray = "Grayscale8"
    case blackAndWhite = "BlackAndWhite1"

    var id: Self { self }

    var title: String {
        switch self {
        case .color: "Цвет"
        case .gray: "Оттенки серого"
        case .blackAndWhite: "Чёрно-белый"
        }
    }
}

enum PaperSize: String, CaseIterable, Identifiable {
    case glass = "Всё стекло"
    case a4 = "A4"
    case letter = "Letter"
    case custom = "Своя область"

    var id: Self { self }

    var region: ScanRegion? {
        switch self {
        case .glass: ScanRegion(x: 0, y: 0, width: ScanRegion.maxWidth, height: ScanRegion.maxHeight)
        case .a4: ScanRegion(x: 0, y: 0, width: 2481, height: ScanRegion.maxHeight)
        case .letter: ScanRegion(x: 0, y: 0, width: 2550, height: 3300)
        case .custom: nil
        }
    }
}

struct ScanRegion {
    // Размеры eSCL в 1/300 дюйма. Привод поддерживает шаг 1/100 дюйма.
    static let maxWidth = 2550
    static let maxHeight = 3507

    let x: Int
    let y: Int
    let width: Int
    let height: Int

    static func custom(x: String, y: String, width: String, height: String) throws -> ScanRegion {
        func units(_ millimeters: String) -> Int? {
            guard let value = Double(millimeters.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: ",", with: ".")), (0...400).contains(value)
            else { return nil }
            return Int((value * 100 / 25.4).rounded()) * 3
        }

        guard let x = units(x), let y = units(y), let width = units(width), let height = units(height),
              width >= 18, height >= 18, x + width <= maxWidth, y + height <= maxHeight
        else { throw ScanFailure.invalidRegion }
        return ScanRegion(x: x, y: y, width: width, height: height)
    }
}

enum ScanFailure: LocalizedError {
    case serviceUnavailable
    case busy
    case unexpectedResponse(Int)
    case invalidJob
    case invalidRegion
    case scanAborted
    case invalidPage
    case exportFailed

    var errorDescription: String? {
        switch self {
        case .serviceUnavailable:
            "Служба сканера недоступна. Проверьте, запущена ли служба HP M1132."
        case .busy:
            "Сканер занят. Дождитесь окончания другого сканирования и повторите."
        case .unexpectedResponse(let code):
            "Служба сканера вернула ошибку HTTP \(code)."
        case .invalidJob:
            "Служба сканера вернула неверный адрес задания."
        case .invalidRegion:
            "Задайте область внутри стекла (215,90 × 296,93 мм). Стороны области должны быть не короче 1,53 мм."
        case .scanAborted:
            "Сканер прервал захват. Проверьте питание и USB-подключение, затем повторите."
        case .invalidPage:
            "Служба сканера вернула повреждённое изображение."
        case .exportFailed:
            "Не удалось записать файл. Проверьте доступ к выбранной папке и свободное место."
        }
    }
}

struct ScannedPage: Identifiable {
    let id = UUID()
    let file: URL
    let dpi: Int

    func preview() -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1400,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct ScanClient {
    let port: UInt16

    private var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/eSCL")! }

    // One session per operation also discards any failed or cancelled transfer.
    private func session(dpi: Int) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        let scanTimeout: TimeInterval = dpi == 1200 ? 750 : 330
        config.timeoutIntervalForRequest = scanTimeout
        config.timeoutIntervalForResource = scanTimeout + 20
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    private func status(_ response: URLResponse) throws -> Int {
        guard let response = response as? HTTPURLResponse else {
            throw ScanFailure.serviceUnavailable
        }
        return response.statusCode
    }

    func capture(dpi: Int, color: ScanColor, region: ScanRegion, into directory: URL) async throws -> ScannedPage {
        try Task.checkCancellation()
        let session = session(dpi: dpi)
        defer { session.finishTasksAndInvalidate() }

        var create = URLRequest(url: baseURL.appendingPathComponent("ScanJobs"), timeoutInterval: 8)
        create.httpMethod = "POST"
        create.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        create.httpBody = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03"
                           xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
          <pwg:Version>2.63</pwg:Version>
          <scan:Intent>Document</scan:Intent>
          <pwg:InputSource>Platen</pwg:InputSource>
          <scan:ColorMode>\(color.rawValue)</scan:ColorMode>
          <scan:XResolution>\(dpi)</scan:XResolution><scan:YResolution>\(dpi)</scan:YResolution>
          <pwg:DocumentFormat>image/png</pwg:DocumentFormat>
          <scan:DocumentFormatExt>image/png</scan:DocumentFormatExt>
          <pwg:ScanRegions><pwg:ScanRegion>
            <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
            <pwg:XOffset>\(region.x)</pwg:XOffset><pwg:YOffset>\(region.y)</pwg:YOffset>
            <pwg:Width>\(region.width)</pwg:Width><pwg:Height>\(region.height)</pwg:Height>
          </pwg:ScanRegion></pwg:ScanRegions>
        </scan:ScanSettings>
        """.utf8)

        let response: URLResponse
        do {
            // Подтверждение POST даёт адрес, по которому можно отменить уже начатый скан.
            let request = create
            (_, response) = try await Task.detached { try await session.data(for: request) }.value
        } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .notConnectedToInternet {
            throw ScanFailure.serviceUnavailable
        }
        let createStatus = try status(response)
        switch createStatus {
        case 201: break
        case 409, 503: throw ScanFailure.busy
        default: throw ScanFailure.unexpectedResponse(createStatus)
        }

        guard let httpResponse = response as? HTTPURLResponse,
              let location = httpResponse.value(forHTTPHeaderField: "Location"),
              let url = URL(string: location, relativeTo: create.url)?.absoluteURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme == "http", components.host == "127.0.0.1", components.port == Int(port),
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              url.pathComponents.count == 4, Array(url.pathComponents.prefix(3)) == ["/", "eSCL", "ScanJobs"],
              UUID(uuidString: url.lastPathComponent) != nil
        else { throw ScanFailure.invalidJob }

        do {
            try Task.checkCancellation()
            let (temporary, documentResponse) = try await session.download(from: url.appendingPathComponent("NextDocument"))
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            let documentStatus = try status(documentResponse)
            switch documentStatus {
            case 200: break
            case 404, 410: throw ScanFailure.scanAborted
            default: throw ScanFailure.unexpectedResponse(documentStatus)
            }
            guard documentResponse.mimeType == "image/png",
                  let source = CGImageSourceCreateWithURL(temporary as CFURL, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  CGImageSourceGetStatus(source) == .statusComplete
            else { throw ScanFailure.invalidPage }
            let file = directory.appendingPathComponent("\(UUID().uuidString).png")
            try FileManager.default.moveItem(at: temporary, to: file)
            return ScannedPage(file: file, dpi: dpi)
        } catch {
            // The caller's task may already be cancelled. Allow DELETE to finish independently.
            await Task.detached {
                var cancel = URLRequest(url: url, timeoutInterval: 5)
                cancel.httpMethod = "DELETE"
                _ = try? await session.data(for: cancel)
            }.value
            throw error
        }
    }
}

enum PageExport {
    private static func image(_ page: ScannedPage) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(page.file as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw ScanFailure.invalidPage }
        return image
    }

    static func writeImage(_ page: ScannedPage, as type: UTType, to file: URL) throws {
        if type == .png {
            try Data(contentsOf: page.file, options: .mappedIfSafe).write(to: file, options: .atomic)
            return
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw ScanFailure.exportFailed }
        CGImageDestinationAddImage(destination, try image(page), [
            kCGImageDestinationLossyCompressionQuality: 0.94,
            kCGImagePropertyDPIWidth: page.dpi,
            kCGImagePropertyDPIHeight: page.dpi,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ScanFailure.exportFailed }
        try (data as Data).write(to: file, options: .atomic)
    }

    static func writePDF(_ pages: [ScannedPage], to file: URL) throws {
        guard !pages.isEmpty else { throw ScanFailure.exportFailed }
        let fm = FileManager.default
        let staging = try fm.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true
        )
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("scan.pdf")
        do {
            guard let context = CGContext(temporary as CFURL, mediaBox: nil, nil)
            else { throw ScanFailure.exportFailed }
            defer { context.closePDF() }
            for page in pages {
                try autoreleasepool {
                    let image = try image(page)
                    var box = CGRect(
                        x: 0, y: 0,
                        width: Double(image.width) * 72 / Double(page.dpi),
                        height: Double(image.height) * 72 / Double(page.dpi)
                    )
                    let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                    context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                    context.draw(image, in: box)
                    context.endPDFPage()
                }
            }
        }
        if fm.fileExists(atPath: file.path) {
            _ = try fm.replaceItemAt(file, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: file)
        }
    }
}
