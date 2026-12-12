import SwiftUI

/// A still, resolution-independent illustration. No timer, animation loop or
/// dependency on the clock. Daylight always means the controller verified Awake.
struct LidLandscape: View, Equatable {
    enum Sky {
        case day, night, sunset, overcast
    }
    let sky: Sky

    var body: some View {
        Canvas(opaque: true) { canvas, size in
            // All scenery is designed in a 336 by 116 artboard. Extend the sky
            // vertically if a longer status needs to wrap.
            canvas.scaleBy(x: size.width / 336, y: size.height / 116)
            let frame = CGRect(x: 0, y: 0, width: 336, height: 116)
            let palette = Palette.forSky(sky)
            let horizon = CGPoint(x: 232, y: 79)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            func polygon(_ vertices: [CGPoint], _ color: Color) {
                var path = Path()
                path.addLines(vertices)
                path.closeSubpath()
                canvas.fill(path, with: .color(color))
            }
            func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            }
            func stroke(_ vertices: [CGPoint], _ color: Color, _ width: CGFloat) {
                var path = Path()
                path.addLines(vertices)
                canvas.stroke(path, with: .color(color), style: .init(lineWidth: width, lineCap: .round))
            }

            canvas.fill(Path(frame), with: .linearGradient(
                Gradient(colors: [palette.zenith, palette.horizon]), startPoint: .zero, endPoint: point(0, 78)
            ))
            let night = sky == .night
            let sun = point(248, night ? 30 : sky == .sunset ? 50 : 35)
            canvas.fill(Path(frame), with: .radialGradient(
                Gradient(colors: [palette.light.opacity(night ? 0.26 : 0.72), .clear]),
                center: sun, startRadius: 6, endRadius: 75
            ))
            if night {
                for (x, y, r): (CGFloat, CGFloat, CGFloat) in [
                    (163, 17, 0.6), (184, 46, 0.8), (193, 12, 1), (215, 33, 0.6),
                    (234, 9, 0.5), (271, 12, 0.75), (276, 33, 0.65), (309, 10, 0.55),
                    (322, 24, 0.95), (286, 19, 0.45), (200, 26, 0.55)
                ] {
                    canvas.fill(disc(x, y, r), with: .color(.white.opacity(0.8)))
                }
                for (x, y): (CGFloat, CGFloat) in [(224, 17), (294, 24), (208, 49)] {
                    polygon([point(x - 2, y), point(x - 0.5, y - 0.5), point(x, y - 3),
                             point(x + 0.5, y - 0.5), point(x + 2, y), point(x + 0.5, y + 0.5),
                             point(x, y + 3), point(x - 0.5, y + 0.5)], palette.light)
                }
                var moon = Path()
                moon.move(to: point(252, 17))
                moon.addCurve(to: point(261, 37), control1: point(232, 11), control2: point(223, 54))
                moon.addCurve(to: point(252, 17), control1: point(249, 41), control2: point(242, 25))
                canvas.fill(moon, with: .color(palette.light))
            } else {
                for radius in [31.0, 24.0] {
                    canvas.fill(disc(sun.x, sun.y, radius), with: .color(palette.light.opacity(0.13)))
                }
                canvas.fill(disc(sun.x, sun.y, 16), with: .color(palette.light))
                // Thin streaks of high cloud and a pair of distant swifts.
                for (x, y, length): (CGFloat, CGFloat, CGFloat) in [
                    (278, 17, 32), (288, 14, 11), (162, 36, 30), (189, 38, 13), (221, 54, 34)
                ] {
                    stroke([point(x, y), point(x + length, y)], .white.opacity(0.38), 1.3)
                }
                for (x, y, scale): (CGFloat, CGFloat, CGFloat) in [(204, 22, 1), (215, 17, 0.65)] {
                    var bird = Path()
                    bird.move(to: point(x - 4 * scale, y - 2 * scale))
                    bird.addQuadCurve(to: point(x, y), control: point(x - scale, y - 2 * scale))
                    bird.addQuadCurve(to: point(x + 4 * scale, y - 2 * scale), control: point(x + scale, y - 2 * scale))
                    canvas.stroke(bird, with: .color(palette.foreground.opacity(0.68)), lineWidth: scale)
                }
            }

            // Successive ridgelines open onto the same lake in every state.
            polygon([point(96, 82), point(150, 43), point(178, 57), point(203, 46),
                     point(226, 62), point(240, 56), point(264, 63), point(323, 36), point(336, 42),
                     point(336, 87), point(101, 87)], palette.distant)
            polygon([point(188, 80), point(237, 64), point(248, 60), point(256, 51),
                     point(264, 53), point(292, 27), point(307, 43), point(318, 39), point(336, 52),
                     point(336, 86), point(188, 86)], palette.rock)
            polygon([point(292, 27), point(307, 43), point(318, 39), point(336, 52),
                     point(336, 82), point(260, 82), point(285, 60), point(279, 61),
                     point(294, 43), point(290, 44)], palette.ridge)
            polygon([point(266, 51), point(292, 27), point(307, 43), point(299, 40),
                     point(298, 44), point(292, 37), point(286, 43), point(282, 42),
                     point(274, 49), point(276, 45)], palette.light.opacity(night ? 0.55 : 0.86))
            polygon([point(182, 85), point(232, 74), point(258, 70), point(293, 58),
                     point(308, 57), point(336, 46), point(336, 86)], palette.ridge)
            polygon([point(0, 22), point(142, 32), point(157, 42), point(174, 49), point(201, 63),
                     point(213, 65), point(253, 82), point(0, 90)], palette.ridge)
            canvas.fill(Path(CGRect(x: 0, y: 80, width: 336, height: 36)), with: .linearGradient(
                Gradient(colors: [palette.water, palette.rock]), startPoint: horizon, endPoint: point(232, 116)
            ))
            for (x, y, width): (CGFloat, CGFloat, CGFloat) in [
                (230, 82, 13), (235, 84, 20), (243, 87, 9), (229, 89, 24),
                (234, 92, 14), (251, 94, 6), (227, 97, 26), (242, 100, 7), (215, 104, 18)
            ] {
                stroke([point(x, y), point(x + width, y)], palette.light.opacity(0.65), 1.1)
            }
            polygon([point(0, 49), point(124, 51), point(166, 64), point(202, 77),
                     point(231, 83), point(0, 92)], palette.shore)
            polygon([point(336, 53), point(301, 64), point(287, 72), point(248, 82),
                     point(336, 85)], palette.shore)
            polygon([point(0, 63), point(132, 75), point(185, 89), point(220, 100),
                     point(261, 110), point(276, 116), point(0, 116)], palette.foreground)
            polygon([point(336, 68), point(306, 81), point(287, 91), point(258, 99),
                     point(212, 116), point(336, 116)], palette.foreground)
            func fir(_ x: CGFloat, _ y: CGFloat, _ height: CGFloat, _ color: Color) {
                let w = height * 0.19
                var tree = Path()
                for (level, width): (CGFloat, CGFloat) in [(0, 0.55), (0.22, 0.83), (0.43, 1)] {
                    tree.move(to: point(x, y - height * (1 - level)))
                    tree.addLine(to: point(x + width * w, y - height * (0.52 - level)))
                    tree.addLine(to: point(x, y - height * (0.56 - level)))
                    tree.addLine(to: point(x - width * w, y - height * (0.52 - level)))
                    tree.closeSubpath()
                }
                tree.addRect(CGRect(x: x - w * 0.11, y: y - height * 0.2, width: w * 0.22, height: height * 0.2))
                canvas.fill(tree, with: .color(color))
            }
            for i in 0..<19 {
                let n = CGFloat(i)
                fir(263 + n * 4, 82 - n * 0.72, 4 + n * 0.6 + CGFloat(i * 7 % 5), palette.shore)
            }
            for (x, y, h): (CGFloat, CGFloat, CGFloat) in [
                (156, 90, 31), (169, 93, 40), (178, 95, 25), (189, 99, 31), (196, 101, 21),
                (204, 103, 15), (212, 105, 11), (258, 103, 12), (267, 101, 17), (273, 100, 14),
                (282, 96, 25), (290, 94, 19), (301, 92, 38), (308, 93, 26), (320, 91, 56),
                (330, 88, 38), (336, 86, 47)
            ] {
                fir(x, y, h, palette.foreground)
            }
            canvas.fill(Path(frame), with: .linearGradient(
                Gradient(stops: [
                    .init(color: palette.ink, location: 0),
                    .init(color: palette.ink.opacity(0.86), location: 0.30),
                    .init(color: palette.ink.opacity(0.62), location: 0.51),
                    .init(color: palette.ink.opacity(0), location: 0.68)
                ]), startPoint: .zero, endPoint: point(336, 0)
            ))
        }
        .accessibilityHidden(true)
    }

    private struct Palette {
        let zenith, horizon, light, distant, rock, ridge, water, shore, foreground, ink: Color

        init(_ sky: Int, _ haze: Int, _ glow: Int, _ far: Int, _ peak: Int, _ slope: Int,
             _ lake: Int, _ hill: Int, _ near: Int, _ shadow: Int) {
            func rgb(_ hex: Int) -> Color {
                Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                      blue: Double(hex & 255) / 255)
            }
            zenith = rgb(sky)
            horizon = rgb(haze)
            light = rgb(glow)
            distant = rgb(far)
            rock = rgb(peak)
            ridge = rgb(slope)
            water = rgb(lake)
            shore = rgb(hill)
            foreground = rgb(near)
            ink = rgb(shadow)
        }

        static func forSky(_ sky: Sky) -> Self {
            switch sky {
            case .day:
                Self(0x55C9C6, 0xFFE79B, 0xFFFBDD, 0x86BCAD, 0x59A69A, 0x328781,
                     0xC8E1B8, 0x13605F, 0x083F43, 0x053F42)
            case .night:
                Self(0x233064, 0xEDABC4, 0xFFF4D9, 0x9588BC, 0x736FB1, 0x4B5398,
                     0xD1AED6, 0x353F79, 0x1B2452, 0x1C224B)
            case .sunset:
                Self(0xBE7980, 0xFFD589, 0xFFF3BC, 0xD48C71, 0xB26159, 0x804964,
                     0xFFCC8F, 0x5C3F57, 0x372740, 0x432940)
            case .overcast:
                Self(0x7195AE, 0xE3E5D7, 0xF6F8DE, 0x89A2AD, 0x6B8B99, 0x516F84,
                     0xBCCCD0, 0x354F65, 0x1B354C, 0x20354E)
            }
        }
    }
}
