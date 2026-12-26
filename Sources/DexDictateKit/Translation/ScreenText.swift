import CoreGraphics
import Foundation
import NaturalLanguage
import Vision

/// Text found in a picture of a window. `box` is in window points, measured from the top left.
public struct ScreenText: Equatable, Sendable {
    public var text: String
    public var box: CGRect
    /// Height of one line, for choosing a matching font size.
    public var lineHeight: CGFloat

    /// Whether it takes up more than one line.
    public var isWrapped: Bool { box.height > lineHeight * 1.8 }

    public init(text: String, box: CGRect, lineHeight: CGFloat) {
        self.text = text
        self.box = box
        self.lineHeight = lineHeight
    }

    /// Joins the lines of a wrapped message so it is translated as a whole. A line only continues
    /// the one above if it starts at the same edge, is one line further down, and the line above
    /// fills most of its column without ending a sentence. That keeps the next sender's name,
    /// which can sit just as close, out of the message. Web pages leave more room between lines, so
    /// a line that starts in lower case may be further down.
    static func messages(from lines: [ScreenText]) -> [ScreenText] {
        var messages: [(message: ScreenText, lastLine: CGRect)] = []
        for line in lines.sorted(by: { $0.box.minY < $1.box.minY }) {
            let column = lines.filter { abs($0.box.minX - line.box.minX) < line.lineHeight * 0.5 }
            let widest = column.map(\.box.width).max() ?? 0
            let spacing = line.text.first(where: \.isLetter)?.isLowercase == true ? 2 : 1.25
            let above = messages.lastIndex { candidate in
                // A line such as "casa." has a much lower box than one with tall letters.
                let last = candidate.lastLine, height = candidate.message.lineHeight
                return abs(last.minX - line.box.minX) < height * 0.5
                    && (height * 0.4...height * 1.3).contains(line.lineHeight)
                    && (height * 0.6...height * spacing).contains(line.box.maxY - last.maxY)
                    && last.width > max(height * 10, widest * 0.8)
                    && !".!?…".contains(candidate.message.text.last ?? " ")
            }
            if let above {
                messages[above].message.text += " " + line.text
                messages[above].message.box = messages[above].message.box.union(line.box)
                messages[above].lastLine = line.box
            } else {
                messages.append((line, line.box))
            }
        }
        return messages.map(\.message)
    }

    /// Which added language `text` is in, or `nil` if it looks English or isn't really text.
    static func foreignLanguage(of text: String, among languages: [String]) -> String? {
        guard text.filter(\.isLetter).count >= 3, !text.contains("://") else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english] + languages.map(TranslationLanguages.recognizerLanguage)
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
              best.key != .english, best.value >= 0.6 else { return nil }
        return languages.first { TranslationLanguages.recognizerLanguage($0) == best.key }
    }
}

/// Reads text from a picture on this Mac with Apple's Vision framework.
public enum ScreenTextReader {
    /// Shown when no reader works. A stuck reader has only recovered by restarting the app.
    struct NotReady: LocalizedError {
        var errorDescription: String? { "Apple's text reader didn't start. Quit and reopen DexDictate, then try again." }
    }

    private static let maximumPixelWidth: CGFloat = 3840

    /// `size` is the window's size in points; the picture may have more pixels than that.
    /// `isBackup` uses Apple's faster reader. It makes more mistakes and knows fewer languages, but
    /// works while the accurate one is stuck.
    static func messages(
        in image: CGImage, size: CGSize, languages: [String], isBackup: Bool = false
    ) async throws -> [ScreenText] {
        try await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = isBackup ? .fast : .accurate
            request.usesLanguageCorrection = true
            let supported = try request.supportedRecognitionLanguages()
            // Reading Greek, say, with a reader that doesn't know it gives nonsense.
            if isBackup, recognitionLanguages(for: languages, supported: supported).count < 2 { throw NotReady() }
            request.recognitionLanguages = recognitionLanguages(for: languages, supported: supported)
            // Small text is misread less when enlarged, the simple reader's most of all.
            let picture = enlarged(image, toWidth: min(size.width * (isBackup ? 3 : 2), maximumPixelWidth))
            try VNImageRequestHandler(cgImage: picture).perform([request])
            let lines = (request.results ?? []).compactMap { observation -> ScreenText? in
                guard let best = observation.topCandidates(1).first, best.confidence >= 0.3 else { return nil }
                let box = observation.boundingBox
                let frame = CGRect(
                    x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                    width: box.width * size.width, height: box.height * size.height
                )
                return ScreenText(text: best.string, box: frame, lineHeight: frame.height)
            }
            return ScreenText.messages(from: lines)
        }.value
    }

    /// `image` itself if it is already that wide.
    static func enlarged(_ image: CGImage, toWidth width: CGFloat) -> CGImage {
        let scale = width / CGFloat(image.width)
        guard scale > 1, let context = CGContext(
            data: nil, width: Int(width), height: Int(CGFloat(image.height) * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage() ?? image
    }

    /// Vision wants "es-ES" where Settings stores "es". English is read too, so it isn't
    /// misread as something else.
    static func recognitionLanguages(for languages: [String], supported: [String]) -> [String] {
        (languages + ["en"]).compactMap { language in
            let wanted = Locale.Language(identifier: language)
            let matches = supported.filter {
                Locale.Language(identifier: $0).languageCode == wanted.languageCode
            }
            return matches.first { Locale.Language(identifier: $0).script == wanted.script } ?? matches.first
        }
    }
}

/// A coarse grey picture of a window, for noticing cheaply which parts changed.
struct ScreenGrid: Equatable {
    static let tile = CGSize(width: 40, height: 20)
    private static let samplesPerSide = 4
    /// Above a blinking text cursor, well below a changed line of text.
    private static let threshold = 128

    let columns: Int
    let rows: Int
    private let samples: [UInt8]

    init?(image: CGImage, size: CGSize) {
        let columns = max(1, Int((size.width / Self.tile.width).rounded(.up)))
        let rows = max(1, Int((size.height / Self.tile.height).rounded(.up)))
        let width = columns * Self.samplesPerSide, height = rows * Self.samplesPerSide
        var pixels = [UInt8](repeating: 0, count: width * height)
        let didDraw = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            // Row 0 of the buffer is the top of the picture.
            let scale = CGSize(
                width: CGFloat(width) / (CGFloat(columns) * Self.tile.width),
                height: CGFloat(height) / (CGFloat(rows) * Self.tile.height)
            )
            let drawn = CGSize(width: size.width * scale.width, height: size.height * scale.height)
            context.draw(image, in: CGRect(origin: CGPoint(x: 0, y: CGFloat(height) - drawn.height), size: drawn))
            return true
        }
        guard didDraw else { return nil }
        self.columns = columns
        self.rows = rows
        samples = pixels
    }

    init(columns: Int, rows: Int, tileValue: (Int, Int) -> UInt8) {
        self.columns = columns
        self.rows = rows
        let side = Self.samplesPerSide
        var values: [UInt8] = []
        for row in 0..<rows * side {
            for column in 0..<columns * side { values.append(tileValue(column / side, row / side)) }
        }
        samples = values
    }

    func isSameSize(as other: ScreenGrid) -> Bool { columns == other.columns && rows == other.rows }

    func differs(from other: ScreenGrid, column: Int, row: Int) -> Bool {
        guard isSameSize(as: other) else { return true }
        let side = Self.samplesPerSide
        var difference = 0
        for y in row * side..<(row + 1) * side {
            for x in column * side..<(column + 1) * side {
                let index = y * columns * side + x
                difference += abs(Int(samples[index]) - Int(other.samples[index]))
            }
        }
        return difference > Self.threshold
    }
}

/// Decides when a window needs reading again. Parts that never hold still, such as video, don't
/// count; text that is scrolling is read once it stops.
struct ScreenChangeTracker {
    private var latest: ScreenGrid?
    private var previous: ScreenGrid?
    private var lastRead: ScreenGrid?

    mutating func add(_ grid: ScreenGrid) {
        previous = latest
        latest = grid
    }

    mutating func markRead() { lastRead = latest }

    var needsReading: Bool {
        guard let latest, let previous else { return false }
        guard let lastRead, lastRead.isSameSize(as: latest) else { return latest.isSameSize(as: previous) }
        for row in 0..<latest.rows {
            for column in 0..<latest.columns
            where latest.differs(from: lastRead, column: column, row: row)
                && !latest.differs(from: previous, column: column, row: row) {
                return true
            }
        }
        return false
    }

    /// Whether what was read inside `box` may no longer be there.
    func hasChanged(in box: CGRect) -> Bool {
        guard let latest, let lastRead, latest.isSameSize(as: lastRead) else { return true }
        let tile = ScreenGrid.tile
        let columns = max(0, Int(box.minX / tile.width))...max(0, Int(box.maxX / tile.width))
        let rows = max(0, Int(box.minY / tile.height))...max(0, Int(box.maxY / tile.height))
        return rows.contains { row in
            row < latest.rows && columns.contains { column in
                column < latest.columns && latest.differs(from: lastRead, column: column, row: row)
            }
        }
    }
}
