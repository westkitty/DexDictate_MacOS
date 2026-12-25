import SwiftUI
import AppKit
import DexDictateKit

/// A dedicated window for viewing transcription history.
@MainActor
class HistoryWindowController: ObservableObject {
    private var window: NSWindow?
    private var engine: TranscriptionEngine?
    private var vocabularyManager: VocabularyManager?
    
    init() {}
    
    func setup(engine: TranscriptionEngine, vocabularyManager: VocabularyManager) {
        self.engine = engine
        self.vocabularyManager = vocabularyManager
    }
    
    func show() {
        guard let engine = engine, let vocabularyManager else { return }
        if window == nil {
            let view = FullHistoryView(history: engine.history, vocabularyManager: vocabularyManager)
            let hosting = NSHostingController(rootView: view)
            window = NSWindow(contentViewController: hosting)
            window?.title = NSLocalizedString("Transcription History", comment: "")
            window?.setContentSize(NSSize(width: 400, height: 500))
            window?.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window?.center()
            window?.isReleasedWhenClosed = false
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

import UniformTypeIdentifiers

struct TextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String
    
    init(text: String) {
        self.text = text
    }
    
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let string = String(data: data, encoding: .utf8)
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = string
    }
    
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let data = text.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return FileWrapper(regularFileWithContents: data)
    }
}

struct FullHistoryView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var history: TranscriptionHistory
    @ObservedObject var vocabularyManager: VocabularyManager
    @State private var isExporting = false
    @State private var document: TextDocument?
    @State private var searchText = ""
    @State private var draft = VocabularyCorrectionDraft()
    @State private var isCorrectionSheetPresented = false
    @State private var cachedAppIcon: NSImage? = nil
    @State private var exportErrorMessage: String?

    private var filteredItems: [HistoryItem] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return history.items
        }

        let query = searchText.localizedLowercase
        return history.items.filter { $0.text.localizedLowercase.contains(query) }
    }
    
    var body: some View {
        ZStack {
            if let nsImage = cachedAppIcon {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 220, height: 220)
                    .opacity(0.08)
                    .allowsHitTesting(false)
            }

            Text("DEXDICTATE")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .tracking(3)
                .foregroundStyle(Color.white.opacity(0.08))
                .rotationEffect(.degrees(-15))
                .allowsHitTesting(false)

        VStack(spacing: 0) {
            // Header
            VStack(spacing: 12) {
                HStack {
                    Text(NSLocalizedString("History", comment: ""))
                        .font(.headline)
                    Spacer()

                    ChromeIconButton(systemName: "square.and.arrow.up", accessibilityText: "Export history") {
                        let content = filteredItems.map { item in
                            let timestamp = item.createdAt.formatted(date: .abbreviated, time: .shortened)
                            return "[\(timestamp)]\n\(item.text)"
                        }.joined(separator: "\n\n")
                        document = TextDocument(text: content)
                        isExporting = true
                    }
                    .help(NSLocalizedString("Export History", comment: ""))
                    .disabled(filteredItems.isEmpty)

                    ChromeIconButton(systemName: "trash", accessibilityText: "Clear history") {
                        MainActorAction.run {
                            history.clear()
                        }
                    }
                    .help(NSLocalizedString("Clear History", comment: ""))
                }

                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search history", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search history")
                    Text("\(filteredItems.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .background(Color.black.opacity(reduceTransparency ? 0.94 : 0.78))
            
            Divider()
            
            // List
            List {
                if history.items.isEmpty {
                    Text(NSLocalizedString("No transcription history.", comment: ""))
                        .foregroundStyle(.secondary)
                        .padding()
                } else if filteredItems.isEmpty {
                    Text(NSLocalizedString("No history matches your search.", comment: ""))
                        .foregroundStyle(.secondary)
                        .padding()
                } else {
                    ForEach(filteredItems) { item in
                        HistoryItemRow(item: item) {
                            draft = VocabularyCorrectionDraft(incorrectPhrase: item.text, correctPhrase: "")
                            isCorrectionSheetPresented = true
                        }
                    }
                }
            }
        }
        }
        .background(
            reduceTransparency
            ? AnyShapeStyle(Color.black.opacity(0.94))
            : AnyShapeStyle(
                LinearGradient(
                    colors: [Color.black.opacity(0.88), Color(red: 0.11, green: 0.12, blue: 0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        )
        .frame(minWidth: 300, minHeight: 300)
        .fileExporter(
            isPresented: $isExporting,
            document: document,
            contentType: .plainText,
            defaultFilename: "Transcription Export"
        ) { result in
            // Previously DEBUG-only: in a Release build a failed export (disk full,
            // permission denied, sandbox issue) gave the user zero feedback — they could
            // easily believe their history was exported when it silently was not.
            switch result {
            case .success(let url):
                Safety.log("FullHistoryView — exported history to \(url.path)", category: .general)
            case .failure(let error):
                Safety.log("FullHistoryView — export failed: \(error.localizedDescription)", category: .general)
                exportErrorMessage = error.localizedDescription
            }
        }
        .alert(
            NSLocalizedString("Export Failed", comment: "History export failure alert title"),
            isPresented: Binding(
                get: { exportErrorMessage != nil },
                set: { if !$0 { exportErrorMessage = nil } }
            )
        ) {
            Button(NSLocalizedString("OK", comment: ""), role: .cancel) { exportErrorMessage = nil }
        } message: {
            Text(exportErrorMessage ?? "")
        }
        .sheet(isPresented: $isCorrectionSheetPresented) {
            VocabularyCorrectionSheet(draft: $draft) {
                try? vocabularyManager.add(
                    original: draft.incorrectPhrase.trimmingCharacters(in: .whitespacesAndNewlines),
                    replacement: draft.correctPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                isCorrectionSheetPresented = false
            }
        }
        .onAppear {
            if cachedAppIcon == nil,
               let url = Safety.resourceBundle.url(forResource: "Assets.xcassets/AppIcon.appiconset/icon", withExtension: "png") {
                cachedAppIcon = NSImage(contentsOf: url)
            }
        }
    }
}

struct HistoryItemRow: View {
    let item: HistoryItem
    var onLearnCorrection: () -> Void

    /// Display-level only (Packet 13) — `item.text` (raw) is never mutated or deleted;
    /// this just decides which variant this row currently shows.
    @State private var showRaw = false

    private var displayContent: HistoryDisplayContent {
        HistoryDisplayContent(item: item)
    }

    private var displayVariant: HistoryTextVariant {
        displayContent.effectiveVariant(preferred: showRaw ? .raw : .cleaned)
    }

    private var displayText: String {
        displayContent.text(preferred: showRaw ? .raw : .cleaned)
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(displayText)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if displayContent.hasDistinctCleanedText {
                    HStack(spacing: 6) {
                        Text(displayVariant.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                        Button(showRaw ? "Use cleaned" : "Use raw") {
                            showRaw.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }

                if let original = item.originalText {
                    Text(original)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if item.isAccuracyRetry {
                    Text("Quality retry")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.cyan)
                }
            }
            Spacer()
            VStack(spacing: 6) {
                ChromeIconButton(systemName: "doc.on.doc", accessibilityText: "Copy history item") {
                    TranscriptCopyAction.copy(displayText)
                }

                if AppSettings.shared.enableCorrectionSheet {
                    ChromeIconButton(systemName: "character.book.closed", accessibilityText: "Learn correction from history item") {
                        onLearnCorrection()
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
