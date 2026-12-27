// make-icons.swift: rasterise KeyDial's SVG masters at exact pixel sizes.
//
// Why WebKit and not NSImage/ImageIO: an NSImage SVG representation rasterises at the
// file's own size and then scales, so a 24 pt master rendered at 48 px comes out blurry, and
// ImageIO refuses SVG outright. A WKWebView snapshot renders the vector at the requested
// size, keeps the alpha channel (template icons must be pure black + alpha) and honours
// the filters in AppIcon.svg.
//
// usage: svg-render <in.svg> <pixels> <out.png> [<in.svg> <pixels> <out.png> …]

import AppKit
import WebKit

final class Snapshotter: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private let pixels: Int
    private let outPath: String
    private var finished = false

    init(pixels: Int, outPath: String) {
        self.pixels = pixels
        self.outPath = outPath
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: pixels, height: pixels),
                        configuration: WKWebViewConfiguration())
        super.init()
        web.navigationDelegate = self
        // Transparent page background: the snapshot must keep the alpha channel.
        web.setValue(false, forKey: "drawsBackground")
    }

    var isFinished: Bool { finished }

    func load(svgPath: String) throws {
        let svg = try String(contentsOfFile: svgPath, encoding: .utf8)
        // The masters carry width/height attributes; this stylesheet makes the SVG fill the
        // viewport instead, so the snapshot is the icon at exactly `pixels`.
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
        html,body{margin:0;padding:0;background:transparent;overflow:hidden}
        svg{width:100vw;height:100vh;display:block}
        </style></head><body>\(svg)</body></html>
        """
        web.loadHTMLString(html, baseURL: URL(fileURLWithPath: svgPath).deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        config.snapshotWidth = NSNumber(value: pixels)
        webView.takeSnapshot(with: config) { [weak self] image, error in
            guard let self else { return }
            if let image, let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                do {
                    try png.write(to: URL(fileURLWithPath: self.outPath))
                    print("  \(self.outPath) \(rep.pixelsWide)x\(rep.pixelsHigh)")
                } catch {
                    FileHandle.standardError.write(Data("error: cannot write \(self.outPath): \(error.localizedDescription)\n".utf8))
                    exit(1)
                }
            } else {
                FileHandle.standardError.write(Data("error: snapshot of \(self.outPath) failed: \(String(describing: error))\n".utf8))
                exit(1)
            }
            self.finished = true
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

var jobs: [(svg: String, pixels: Int, out: String)] = []
let args = Array(CommandLine.arguments.dropFirst())
guard !args.isEmpty, args.count % 3 == 0 else {
    FileHandle.standardError.write(Data("usage: svg-render <in.svg> <pixels> <out.png> […]\n".utf8))
    exit(64)
}
var index = 0
while index + 2 < args.count {
    guard let pixels = Int(args[index + 1]), pixels > 0 else {
        FileHandle.standardError.write(Data("error: bad pixel size \(args[index + 1])\n".utf8))
        exit(64)
    }
    jobs.append((args[index], pixels, args[index + 2]))
    index += 3
}

for job in jobs {
    let snapshotter = Snapshotter(pixels: job.pixels, outPath: job.out)
    do { try snapshotter.load(svgPath: job.svg) }
    catch {
        FileHandle.standardError.write(Data("error: cannot read \(job.svg): \(error.localizedDescription)\n".utf8))
        exit(1)
    }
    let deadline = Date().addingTimeInterval(30)
    while !snapshotter.isFinished && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    if !snapshotter.isFinished {
        FileHandle.standardError.write(Data("error: rendering \(job.svg) timed out\n".utf8))
        exit(1)
    }
}
