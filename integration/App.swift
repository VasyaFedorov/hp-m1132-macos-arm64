import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ScanSession: ObservableObject {
    @Published var color = ScanColor.color
    @Published var size = PaperSize.glass
    @Published var dpi = 300
    @Published var x = "0"
    @Published var y = "0"
    @Published var width = "100"
    @Published var height = "150"
    @Published var selection: UUID?
    @Published private(set) var preview: CGImage?
    @Published private(set) var pages: [ScannedPage] = []
    @Published private(set) var scanning = false
    @Published private(set) var exporting = false
    @Published private(set) var choosingDestination = false
    @Published private(set) var message: String?
    @Published var errorMessage: String?

    private(set) var unsavedPages = Set<UUID>()
    private var scanTask: Task<Void, Never>?
    private let client: ScanClient
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m1132-\(UUID().uuidString)", isDirectory: true)

    init(port: UInt16) {
        client = ScanClient(port: port)
    }

    var selectedPage: ScannedPage? { pages.first { $0.id == selection } }
    var busy: Bool { scanning || exporting || choosingDestination }

    func capture() {
        guard !busy else { return }
        let (dpi, color) = (dpi, color)
        let region: ScanRegion
        do {
            region = try size.region ?? ScanRegion.custom(x: x, y: y, width: width, height: height)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        scanning = true
        message = "Сканирование…"
        scanTask = Task {
            defer {
                scanning = false
                scanTask = nil
            }
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let page = try await client.capture(dpi: dpi, color: color, region: region, into: directory)
                pages.append(page)
                unsavedPages.insert(page.id)
                selection = page.id
                message = "Страница добавлена. Можно заменить лист и сканировать следующий."
            } catch {
                if Task.isCancelled {
                    message = "Сканирование отменено."
                } else {
                    message = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancel() {
        guard let scanTask, !scanTask.isCancelled else { return }
        message = "Отмена сканирования…"
        scanTask.cancel()
    }

    func removePage() {
        guard !busy, let index = pages.firstIndex(where: { $0.id == selection }) else { return }
        do {
            try FileManager.default.removeItem(at: pages[index].file)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        unsavedPages.remove(pages[index].id)
        pages.remove(at: index)
        selection = pages.isEmpty ? nil : pages[min(index, pages.count - 1)].id
        message = "Страница удалена."
    }

    func save(_ format: UTType) {
        guard !busy, !pages.isEmpty else { return }
        let page = selectedPage
        if format != .pdf && page == nil { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [format]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = format == .pdf
            ? "Скан.pdf"
            : "Скан \((pages.firstIndex { $0.id == selection } ?? 0) + 1).\(format == .png ? "png" : "jpg")"
        choosingDestination = true
        let completion: (NSApplication.ModalResponse) -> Void = { [self] response in
            choosingDestination = false
            guard response == .OK, let file = panel.url else { return }
            export(format, page: page, to: file)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func export(_ format: UTType, page: ScannedPage?, to file: URL) {
        let pages = pages
        exporting = true
        message = "Сохранение…"
        Task {
            defer { exporting = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    if format == .pdf {
                        try PageExport.writePDF(pages, to: file)
                    } else if let page {
                        try PageExport.writeImage(page, as: format, to: file)
                    }
                }.value
                if format == .pdf {
                    unsavedPages.subtract(pages.map(\.id))
                } else if let page {
                    unsavedPages.remove(page.id)
                }
                message = "Сохранён файл «\(file.lastPathComponent)»."
            } catch {
                message = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    func updatePreview() async {
        preview = nil
        guard let page = selectedPage else { return }
        let image = await Task.detached(priority: .userInitiated) { page.preview() }.value
        if !Task.isCancelled { preview = image }
    }

    func purgeTemporaryPages() {
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var session: ScanSession?
    var reopenWindow: (() -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        if session.busy { return .terminateCancel }
        if !session.unsavedPages.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Есть несохранённые страницы"
            alert.informativeText = "Если завершить работу, эти страницы будут удалены."
            alert.addButton(withTitle: "Продолжить работу")
            alert.addButton(withTitle: "Завершить без сохранения")
            guard alert.runModal() == .alertSecondButtonReturn else {
                reopenWindow?()
                return .terminateCancel
            }
        }
        session.purgeTemporaryPages()
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { reopenWindow?() }
        return true
    }
}

struct ScanWindow: View {
    @ObservedObject var session: ScanSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Picker("Лист", selection: $session.size) {
                    ForEach(PaperSize.allCases) { size in Text(size.rawValue).tag(size) }
                }
                .disabled(session.busy)
                Picker("Цвет", selection: $session.color) {
                    ForEach(ScanColor.allCases) { color in Text(color.title).tag(color) }
                }
                .disabled(session.busy)
                Picker("Разрешение", selection: $session.dpi) {
                    ForEach([150, 300, 600, 1200], id: \.self) { dpi in Text("\(dpi) dpi").tag(dpi) }
                }
                .disabled(session.busy)
                Spacer()
                if session.scanning {
                    Button("Отменить", action: session.cancel)
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Сканировать", action: session.capture)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(session.busy)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            if session.size == .custom {
                HStack(spacing: 12) {
                    Text("Область, мм").foregroundStyle(.secondary)
                    LabeledContent("X") { TextField("X", text: $session.x).labelsHidden() }
                    LabeledContent("Y") { TextField("Y", text: $session.y).labelsHidden() }
                    LabeledContent("Ширина") { TextField("Ширина", text: $session.width).labelsHidden() }
                    LabeledContent("Высота") { TextField("Высота", text: $session.height).labelsHidden() }
                }
                .textFieldStyle(.roundedBorder)
                .disabled(session.busy)
                .padding(.horizontal, 18)
                .padding(.bottom, 12)
            }

            Divider()

            HSplitView {
                VStack(spacing: 0) {
                    List(selection: $session.selection) {
                        ForEach(Array(session.pages.enumerated()), id: \.element.id) { index, page in
                            Label("Страница \(index + 1)", systemImage: "doc")
                                .tag(page.id)
                        }
                    }
                    Divider()
                    HStack {
                        Button(action: session.removePage) {
                            Image(systemName: "minus")
                        }
                        .help("Удалить выбранную страницу")
                        .accessibilityLabel("Удалить выбранную страницу")
                        .disabled(session.selectedPage == nil || session.busy)
                        Spacer()
                    }
                    .padding(8)
                }
                .frame(minWidth: 140, idealWidth: 175, maxWidth: 220)

                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let preview = session.preview {
                        Image(decorative: preview, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .padding(18)
                            .shadow(color: .black.opacity(0.18), radius: 5, y: 1)
                            .accessibilityLabel("Предпросмотр выбранной страницы")
                    } else {
                        ContentUnavailableView(
                            "Нет страниц", systemImage: "scanner",
                            description: Text("Положите лист на стекло и нажмите «Сканировать».")
                        )
                    }
                }
                .frame(minWidth: 380, minHeight: 350)
            }

            Divider()

            HStack(spacing: 12) {
                if session.scanning || session.exporting {
                    ProgressView().controlSize(.small)
                }
                if let message = session.message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu("Сохранить") {
                    Button("Все страницы в PDF") { session.save(.pdf) }
                    Divider()
                    Button("Выбранную страницу в PNG") { session.save(.png) }
                        .disabled(session.selectedPage == nil)
                    Button("Выбранную страницу в JPEG") { session.save(.jpeg) }
                        .disabled(session.selectedPage == nil)
                }
                .fixedSize()
                .disabled(session.pages.isEmpty || session.busy)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 740, minHeight: 470)
        .task(id: session.selection) {
            await session.updatePreview()
        }
        .alert(
            "Ошибка",
            isPresented: Binding(get: { session.errorMessage != nil }, set: {
                if !$0 { session.errorMessage = nil }
            }),
            presenting: session.errorMessage
        ) { _ in
            Button("Закрыть", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }
}

@main
struct M1132App: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var session: ScanSession
    @Environment(\.openWindow) private var openWindow

    init() {
        let port = UInt16(ProcessInfo.processInfo.environment["M1132_SCAN_PORT"] ?? "") ?? 18132
        _session = StateObject(wrappedValue: ScanSession(port: port == 0 ? 18132 : port))
    }

    var body: some Scene {
        Window("Сканер HP M1132", id: "scanner") {
            ScanWindow(session: session)
                .onAppear {
                    appDelegate.session = session
                    appDelegate.reopenWindow = { openWindow(id: "scanner") }
                }
        }
        .defaultSize(width: 870, height: 630)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Открыть окно сканера") { openWindow(id: "scanner") }
                    .keyboardShortcut("n")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Сохранить все страницы в PDF") { session.save(.pdf) }
                    .keyboardShortcut("s")
                    .disabled(session.pages.isEmpty || session.busy)
            }
        }
    }
}
