import CoreGraphics
import Foundation
import UIKit

/// Genere une mire studio 16:9 animee (CoreGraphics) pour le mode Simulation / Camera Virtuelle.
enum SimulationFrameRenderer {
    static func renderFrame(
        animTime: Double,
        zoomPercent: Double,
        iso: String,
        isRecording: Bool,
        touchAFSet: Bool,
        touchAFX: Double,
        touchAFY: Double
    ) -> UIImage? {
        let width = 960
        let height = 540
        let w = CGFloat(width)
        let h = CGFloat(height)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // Facteur de zoom simule Clear Image Zoom (1.0x -> 2.0x)
        let ciz = CGFloat(1.0 + max(0.0, min(100.0, zoomPercent)) / 100.0)

        var exposureAlpha: CGFloat = 1.0
        switch iso {
        case "100": exposureAlpha = 0.72
        case "200": exposureAlpha = 0.82
        case "400": exposureAlpha = 0.92
        case "1600": exposureAlpha = 1.08
        case "3200": exposureAlpha = 1.15
        case "6400": exposureAlpha = 1.22
        case "12800": exposureAlpha = 1.30
        default: exposureAlpha = 1.0
        }

        // Fond studio cyclorama
        let topCol = CGColor(
            red: min(1.0, 0.14 * exposureAlpha),
            green: min(1.0, 0.18 * exposureAlpha),
            blue: min(1.0, 0.25 * exposureAlpha),
            alpha: 1.0
        )
        let botCol = CGColor(
            red: min(1.0, 0.06 * exposureAlpha),
            green: min(1.0, 0.08 * exposureAlpha),
            blue: min(1.0, 0.12 * exposureAlpha),
            alpha: 1.0
        )
        if let grad = CGGradient(colorsSpace: colorSpace, colors: [botCol, topCol] as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
        }

        // Transformation Clear Image Zoom centree
        ctx.saveGState()
        ctx.translateBy(x: w * 0.5, y: h * 0.5)
        ctx.scaleBy(x: ciz, y: ciz)
        ctx.translateBy(x: -w * 0.5, y: -h * 0.5)

        // Grille de studio
        ctx.setStrokeColor(CGColor(red: 0.24, green: 0.34, blue: 0.48, alpha: 0.35))
        ctx.setLineWidth(1.0)
        for col in 0...16 {
            let x = CGFloat(col) * (w / 16.0)
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: h))
        }
        for row in 0...9 {
            let y = CGFloat(row) * (h / 9.0)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: w, y: y))
        }
        ctx.strokePath()

        // Halo projecteur studio
        let lightX = w * CGFloat(0.32 + 0.06 * cos(animTime * 0.45))
        let lightY = h * 0.72
        if let spotGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: 0.45, green: 0.65, blue: 0.95, alpha: 0.42),
                CGColor(red: 0.10, green: 0.16, blue: 0.28, alpha: 0.0)
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawRadialGradient(
                spotGrad,
                startCenter: CGPoint(x: lightX, y: lightY),
                startRadius: 4,
                endCenter: CGPoint(x: lightX, y: lightY),
                endRadius: 240,
                options: []
            )
        }

        // Sujet principal anime (cible optique concentrique pour evaluer le zoom)
        let subjX = w * CGFloat(0.50 + 0.07 * sin(animTime * 0.65))
        let subjY = h * CGFloat(0.50 + 0.03 * cos(animTime * 0.90))
        let radii: [(CGFloat, CGColor)] = [
            (84, CGColor(red: 0.20, green: 0.48, blue: 0.78, alpha: 0.95)),
            (58, CGColor(red: 0.32, green: 0.66, blue: 0.88, alpha: 0.95)),
            (32, CGColor(red: 0.55, green: 0.82, blue: 0.96, alpha: 0.95)),
            (14, CGColor(red: 0.94, green: 0.78, blue: 0.40, alpha: 1.0))
        ]
        for (r, col) in radii {
            ctx.setFillColor(col)
            ctx.fillEllipse(in: CGRect(x: subjX - r, y: subjY - r, width: r * 2, height: r * 2))
        }

        // Sujet secondaire tiers droit
        let secX = w * 0.75
        let secY = h * 0.62
        ctx.setFillColor(CGColor(red: 0.72, green: 0.34, blue: 0.40, alpha: 0.88))
        ctx.fillEllipse(in: CGRect(x: secX - 36, y: secY - 36, width: 72, height: 72))

        ctx.restoreGState()

        // Mires couleur broadcast (bas-gauche dans repere CoreGraphics origine bas-gauche)
        let barColors: [CGColor] = [
            CGColor(red: 0.86, green: 0.86, blue: 0.86, alpha: 1.0),
            CGColor(red: 0.84, green: 0.78, blue: 0.14, alpha: 1.0),
            CGColor(red: 0.14, green: 0.78, blue: 0.82, alpha: 1.0),
            CGColor(red: 0.16, green: 0.76, blue: 0.25, alpha: 1.0),
            CGColor(red: 0.80, green: 0.22, blue: 0.78, alpha: 1.0),
            CGColor(red: 0.82, green: 0.18, blue: 0.18, alpha: 1.0),
            CGColor(red: 0.18, green: 0.30, blue: 0.86, alpha: 1.0)
        ]
        for (idx, col) in barColors.enumerated() {
            ctx.setFillColor(col)
            ctx.fill(CGRect(x: 28 + CGFloat(idx) * 26, y: 26, width: 26, height: 22))
        }

        // Curseur synchro A/V (bas-droite)
        ctx.setFillColor(CGColor(red: 0.14, green: 0.18, blue: 0.24, alpha: 1.0))
        ctx.fill(CGRect(x: 700, y: 32, width: 220, height: 8))
        let cursorOffset = CGFloat(0.5 + 0.5 * sin(animTime * 4.0)) * 204.0
        ctx.setFillColor(CGColor(red: 0.0, green: 0.84, blue: 1.0, alpha: 1.0))
        ctx.fill(CGRect(x: 700 + cursorOffset, y: 26, width: 16, height: 20))

        // Voyant Tally REC en haut a gauche (y haut = h - 44 en CoreGraphics)
        if isRecording && (Int(animTime * 2.0) % 2 == 0) {
            ctx.setFillColor(CGColor(red: 0.94, green: 0.15, blue: 0.15, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: 28, y: h - 46, width: 16, height: 16))
        }

        // Mire Touch AF sur la trame simulee
        if touchAFSet {
            let px = w * CGFloat(touchAFX / 100.0)
            let py = h * (1.0 - CGFloat(touchAFY / 100.0))
            ctx.setStrokeColor(CGColor(red: 0.24, green: 0.94, blue: 0.50, alpha: 0.95))
            ctx.setLineWidth(2.5)
            ctx.move(to: CGPoint(x: px - 14, y: py))
            ctx.addLine(to: CGPoint(x: px + 14, y: py))
            ctx.move(to: CGPoint(x: px, y: py - 14))
            ctx.addLine(to: CGPoint(x: px, y: py + 14))
            ctx.strokePath()
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
