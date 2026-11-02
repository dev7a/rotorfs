import CoreGraphics
import Foundation

// Draws the RotorFS menu bar glyph — the three rotor arcs and the Thunderbolt
// bolt of App/AppIcon.icon, without the porthole's glass, view or ring, and
// with thinner arcs and a larger bolt so both read at menu bar size — into a
// single-page vector PDF sized for an 18 pt status item. Everything is black;
// the asset catalog marks the image as a template so AppKit tints it. From
// the repository root:
//
//   swift script/make_menu_bar_icon.swift App/Assets.xcassets/MenuBarIcon.imageset/MenuBarIcon.pdf
//
// Quartz always gives the file an Info dictionary, which names the macOS
// build that wrote it and when, and gives the trailer a file ID; no key of
// the PDF context leaves either out. So the script removes both once Quartz
// has closed the file. Quartz writes the Info dictionary as the last object,
// right before the cross-reference table, so the file is cut where it starts:
// the table loses its entry and the trailer keeps only /Size and /Root. No
// other object moves, so every other offset in the table still holds. The
// script stops, and leaves Quartz's file, if the file is laid out any other
// way.

let designPaths: CGMutablePath = {
    // Three arcs on one circle, 70 degrees each with 50-degree gaps, starting
    // at the top and every 120 degrees after it, as in the icon's rim.svg.
    let arcs = CGMutablePath()
    for start in [-90.0, 30.0, 150.0] {
        let arc = CGMutablePath()
        arc.addArc(center: .zero, radius: 74,
                   startAngle: start * .pi / 180, endAngle: (start + 70) * .pi / 180,
                   clockwise: false)
        arcs.addPath(arc)
    }

    let toIconSpace = CGAffineTransform(translationX: 128, y: 128)
    let strokedArcs = arcs.copy(strokingWithWidth: 10,
                                lineCap: .round,
                                lineJoin: .round,
                                miterLimit: 10)
    let glyph = CGMutablePath()
    glyph.addPath(strokedArcs, transform: toIconSpace)

    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: 140, y: 62))
    bolt.addLine(to: CGPoint(x: 102, y: 136))
    bolt.addLine(to: CGPoint(x: 132, y: 136))
    bolt.addLine(to: CGPoint(x: 122, y: 194))
    bolt.addLine(to: CGPoint(x: 166, y: 114))
    bolt.addLine(to: CGPoint(x: 134, y: 114))
    bolt.closeSubpath()
    glyph.addPath(bolt)
    return glyph
}()

let canvas: CGFloat = 18
let target: CGFloat = 16
let bounds = designPaths.boundingBoxOfPath
let scale = target / max(bounds.width, bounds.height)

// The design space has y growing downward; PDF has y growing upward.
var transform = CGAffineTransform.identity
transform = transform.translatedBy(x: canvas / 2, y: canvas / 2)
transform = transform.scaledBy(x: scale, y: -scale)
transform = transform.translatedBy(x: -bounds.midX, y: -bounds.midY)

guard let glyph = designPaths.copy(using: &transform) else {
    FileHandle.standardError.write(Data("could not transform the glyph path\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: MakeMenuBarIcon <output.pdf>\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1])
var mediaBox = CGRect(x: 0, y: 0, width: canvas, height: canvas)
guard let context = CGContext(output as CFURL, mediaBox: &mediaBox, nil) else {
    FileHandle.standardError.write(Data("could not open the PDF context\n".utf8))
    exit(1)
}
context.beginPDFPage(nil)
context.setFillColor(CGColor(colorSpace: CGColorSpaceCreateDeviceGray(),
                             components: [0, 1])!)
context.addPath(glyph)
context.fillPath()
context.endPDFPage()
context.closePDF()

/// The file without its Info dictionary and file ID, or nil unless Quartz
/// laid it out as the header describes.
func withoutDocumentInfo(_ pdf: Data) -> Data? {
    // ISO Latin 1 maps each byte to one UTF-16 unit, so NSString offsets are
    // byte offsets, and the compressed content stream survives the round trip.
    guard let text = String(data: pdf, encoding: .isoLatin1) else { return nil }
    let string = text as NSString
    let tail = try! NSRegularExpression(pattern: #"""
        xref\n0 (\d+)\n((?:\d{10} \d{5} [fn] \n)+)trailer\n<< /Size (\d+) /Root (\d+) 0 R /Info (\d+) 0 R /ID \[ <[0-9a-f]{32}>\s<[0-9a-f]{32}> \] >>\nstartxref\n(\d+)\n%%EOF\n\z
        """#)
    guard let match = tail.firstMatch(
        in: text, range: NSRange(location: 0, length: string.length)) else { return nil }
    func number(_ group: Int) -> Int { Int(string.substring(with: match.range(at: group)))! }
    let size = number(3), root = number(4), info = number(5)
    let table = string.substring(with: match.range(at: 2))
    let entries = stride(from: 0, to: table.utf16.count, by: 20).map {
        (table as NSString).substring(with: NSRange(location: $0, length: 20))
    }
    let offsets = entries.dropFirst().map { Int($0.prefix(10))! }
    guard number(1) == size, entries.count == size, info == size - 1,
          number(6) == match.range.location,
          let infoOffset = offsets.last, infoOffset < match.range.location,
          offsets.allSatisfy({ $0 <= infoOffset })
    else { return nil }
    let infoObject = string.substring(with: NSRange(
        location: infoOffset, length: match.range.location - infoOffset))
    guard infoObject.hasPrefix("\(info) 0 obj\n<<"), infoObject.hasSuffix(">>\nendobj\n"),
          infoObject.components(separatedBy: "endobj").count == 2
    else { return nil }
    let stripped = string.substring(to: infoOffset)
        + "xref\n0 \(size - 1)\n" + entries.prefix(size - 1).joined()
        + "trailer\n<< /Size \(size - 1) /Root \(root) 0 R >>\n"
        + "startxref\n\(infoOffset)\n%%EOF\n"
    return stripped.data(using: .isoLatin1)
}

guard let written = try? Data(contentsOf: output),
      let stripped = withoutDocumentInfo(written) else {
    FileHandle.standardError.write(Data("Quartz laid out the PDF in a way this script does not know\n".utf8))
    exit(1)
}
do {
    try stripped.write(to: output, options: .atomic)
} catch {
    FileHandle.standardError.write(Data("could not write the PDF: \(error)\n".utf8))
    exit(1)
}
let box = glyph.boundingBoxOfPath
print("glyph \(box.width) x \(box.height) in an \(canvas) pt canvas")
