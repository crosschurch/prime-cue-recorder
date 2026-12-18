import CoreGraphics
import CueCore
import Foundation
import ImageIO
import Vision

/// Reads slides from screenshots of ProPresenter's slide grid, for when ProPresenter itself is on
/// a computer this Mac can't reach.
///
/// Each slide is a thumbnail over a colored bar with its number and, at the start of a group, the
/// group's name. Text recognition misses some lone digits, so numbers come from the grid: slides
/// count left to right, top to bottom, and the ones that were read fix where the count starts.
public enum SlideScreenshots {
    struct Line { let text: String; let box: CGRect }   // pixels, origin top left

    public static func read(_ urls: [URL]) async throws -> [DeckSlide] {
        var images: [CGImage] = []
        for url in urls {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            images.append(image)
        }
        return try await read(images: images)
    }

    public static func read(images: [CGImage]) async throws -> [DeckSlide] {
        let pages = try await withThrowingTaskGroup(of: (Int, [Cell]).self) { group in
            for (i, image) in images.enumerated() { group.addTask { (i, cells(try recognize(image), image: image)) } }
            var pages = [[Cell]](repeating: [], count: images.count)
            for try await (i, c) in group { pages[i] = c }
            return pages
        }
        return merge(pages)
    }

    struct Cell { let number: Int; let label: String?; let text: String }

    /// Screenshots overlap, so a slide can be in two of them, cut off in one.
    static func merge(_ pages: [[Cell]]) -> [DeckSlide] {
        var byNumber: [Int: Cell] = [:]
        for cell in pages.joined() {
            if let old = byNumber[cell.number] {
                byNumber[cell.number] = Cell(number: cell.number, label: old.label ?? cell.label,
                                             text: cell.text.count > old.text.count ? cell.text : old.text)
            } else {
                byNumber[cell.number] = cell
            }
        }
        var group = ""
        return byNumber.keys.sorted().map { n in
            group = byNumber[n]!.label ?? group
            return DeckSlide(number: n, group: group, text: byNumber[n]!.text)
        }
    }

    /// Slide numbers missing from a deck, e.g. because a row wasn't in any screenshot.
    public static func missing(in slides: [DeckSlide]) -> [Int] {
        guard let last = slides.map(\.number).max() else { return [] }
        return Array(Set(1...last).subtracting(slides.map(\.number))).sorted()
    }

    static func recognize(_ image: CGImage) throws -> [Line] {
        // Slide numbers are tiny in a screenshot at normal size; bigger reads better.
        let scale = image.width < 2400 ? 2 : 1
        let w = image.width * scale, h = image.height * scale
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let large = context.makeImage() else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.008
        try VNImageRequestHandler(cgImage: large).perform([request])
        return (request.results ?? []).compactMap { found in
            guard let text = found.topCandidates(1).first?.string else { return nil }
            let b = found.boundingBox
            return Line(text: text, box: CGRect(x: b.minX * CGFloat(image.width), y: (1 - b.maxY) * CGFloat(image.height),
                                                width: b.width * CGFloat(image.width), height: b.height * CGFloat(image.height)))
        }
    }

    static func cells(_ lines: [Line], image: CGImage) -> [Cell] {
        // "13 Verse 4" or a lone "14".
        struct Footer { let number: Int; let label: String?; let box: CGRect }
        let numbered: [Footer] = lines.compactMap { line in
            guard let m = line.text.wholeMatch(of: #/\s*(\d{1,3})(?:\s+(\D.*))?/#), let n = Int(m.1), n > 0 else { return nil }
            return Footer(number: n, label: m.2.map { String($0).trimmingCharacters(in: .whitespaces) }, box: line.box)
        }
        guard numbered.count >= 2 else { return [] }

        let width = CGFloat(image.width)
        func clusters(_ values: [CGFloat], within: CGFloat) -> [CGFloat] {
            var groups: [[CGFloat]] = []
            for v in values.sorted() {
                if let last = groups.last?.last, v - last <= within { groups[groups.count - 1].append(v) } else { groups.append([v]) }
            }
            return groups.map { $0[$0.count / 2] }
        }
        // A slide's own words can be a number too ("10"), but they don't line up at the left of a
        // column, so the best-agreeing numbering below leaves them out.
        let lefts = clusters(numbered.map(\.box.minX), within: width * 0.02)
        let rows = clusters(numbered.map(\.box.midY), within: 8 * max(1, width / 1000))
        let pitch = zip(lefts.dropFirst(), lefts).map { $0 - $1 }.filter { $0 > width * 0.05 }.min() ?? width
        let rowPitch = zip(rows.dropFirst(), rows).map { $0 - $1 }.filter { $0 > 20 }.min() ?? pitch * 0.65
        let left = lefts[0].truncatingRemainder(dividingBy: pitch)
        let maxColumns = max(1, Int(((width - left) / pitch).rounded(.down)) + 1)

        func place(_ f: Footer) -> (row: Int, column: Int) {
            (Int(((f.box.midY - rows[0]) / rowPitch).rounded()), Int(((f.box.minX - left) / pitch).rounded()))
        }
        var best: (columns: Int, first: Int, votes: Int) = (1, 1, 0)
        for columns in 1...maxColumns {
            var votes: [Int: Int] = [:]
            for f in numbered {
                let p = place(f)
                if p.column < columns { votes[f.number - p.row * columns - p.column, default: 0] += 1 }
            }
            if let top = votes.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), top.value > best.votes {
                best = (columns, top.key, top.value)
            }
        }
        guard best.votes >= 2 else { return [] }

        let pixels = Pixels(image)
        var result: [Cell] = []
        let lastRow = numbered.map { place($0).row }.max() ?? 0
        grid: for row in 0...lastRow {
            let bar = rows[0] + CGFloat(row) * rowPitch
            for column in 0..<best.columns {
                let number = best.first + row * best.columns + column
                guard number > 0 else { continue }
                let x = left + CGFloat(column) * pitch
                let footer = numbered.first { let p = place($0); return $0.number == number && p.row == row && p.column == column }
                // After the last slide there's no bar, which stands out from what's above and below it.
                let middle = CGPoint(x: x + pitch * 0.6, y: bar)
                let reach = rowPitch * 0.085
                guard footer != nil
                        || pixels.differs(middle, from: CGPoint(x: middle.x, y: bar - reach))
                        && pixels.differs(middle, from: CGPoint(x: middle.x, y: bar + reach)) else { break grid }
                let area = CGRect(x: x - pitch * 0.01, y: bar - rowPitch * 0.93, width: pitch * 0.97, height: rowPitch * 0.86)
                let words = lines.filter { line in
                    area.contains(CGPoint(x: line.box.midX, y: line.box.midY))
                        // The hot key badge in a slide's corner.
                        && !(line.text.count <= 2 && line.box.maxX < x + pitch * 0.12)
                }
                // Lines of text, top to bottom; pieces of one line, left to right.
                .sorted { abs($0.box.midY - $1.box.midY) > $0.box.height * 0.5 ? $0.box.midY < $1.box.midY : $0.box.minX < $1.box.minX }
                result.append(Cell(number: number, label: footer?.label, text: words.map(\.text).joined(separator: "\n")))
            }
        }
        return result
    }

    private struct Pixels {
        let data: [UInt8], width: Int, height: Int

        init(_ image: CGImage) {
            width = image.width; height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes {
                let context = CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                        bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            data = bytes
        }

        func differs(_ a: CGPoint, from b: CGPoint) -> Bool {
            func color(_ p: CGPoint) -> [Int]? {
                let x = Int(p.x), y = Int(p.y)
                guard (0..<width).contains(x), (0..<height).contains(y) else { return nil }
                return (0..<3).map { Int(data[(y * width + x) * 4 + $0]) }
            }
            guard let a = color(a), let b = color(b) else { return false }
            return zip(a, b).map { abs($0 - $1) }.max()! > 24
        }
    }
}
