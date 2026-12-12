// SPDX-License-Identifier: GPL-2.0-or-later
import CoreGraphics
import CoreText
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: make_duplex_testpage.swift OUTPUT.pdf\n".utf8))
    exit(2)
}

var sheet = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
guard let context = CGContext(destination as CFURL, mediaBox: &sheet, nil) else {
    FileHandle.standardError.write(Data("Could not create PDF at \(destination.path)\n".utf8))
    exit(1)
}

func centeredText(_ text: String, _ points: CGFloat, _ baseline: CGFloat) {
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, points, nil)
    let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    context.textPosition = CGPoint(x: (sheet.width - width) / 2, y: baseline)
    CTLineDraw(line, context)
}

for isFront in [true, false] {
    context.beginPDFPage(nil)
    context.setFillColor(gray: 0, alpha: 1)

    // Different bar widths identify the edges from a distance.
    context.fill(CGRect(x: 30, y: sheet.height - 44, width: sheet.width - 60, height: 12))
    context.fill(CGRect(x: (sheet.width - 200) / 2, y: 32, width: 200, height: 7))
    context.fill(CGRect(x: (sheet.width - 200) / 2, y: 46, width: 200, height: 7))
    centeredText(isFront ? "TOP — К ВАМ" : "TOP — ВЕРХ ОБОРОТА", 27, sheet.height - 83)
    centeredText(isFront ? "BOTTOM — К РОЛИКУ" : "BOTTOM — НИЗ ОБОРОТА", 27, 74)

    centeredText(isFront ? "1. ЛИЦЕВАЯ СТОРОНА" : "2. ОБОРОТ", 32, 465)
    if isFront {
        centeredText("После паузы положите лист печатной стороной вниз.", 17, 408)
        centeredText("Подайте нижним краем с двойной полосой.", 17, 380)
    } else {
        centeredText("Проверьте положение меток после переворота.", 17, 408)
    }
    context.endPDFPage()
}
context.closePDF()
