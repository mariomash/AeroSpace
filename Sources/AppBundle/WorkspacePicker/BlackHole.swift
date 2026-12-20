import AppKit
import Common
import QuartzCore

// A distant observer looking down 7 degrees onto a thin disk around a
// Schwarzschild black hole. Distances and times use G = c = M = 1.
nonisolated enum PickerBlackHole {
    // Keep the 36M × 28M field of view independent of display resolution.
    private static let pixelsPerM = 8
    private static let width = 36 * pixelsPerM, height = 28 * pixelsPerM
    private static let duration = 1.6
    private static let frameCount = 40
    private static let inclination = 83.0 * Double.pi / 180
    private static let sinI = sin(inclination), cosI = cos(inclination)
    static let size = NSSize(width: width / 2, height: height / 2)

    private struct Hit {
        let radius: Double
        let azimuth: Double
        let delay: Double
        let shift: Double
    }

    // Trace backwards from infinity in the ray's orbital plane. For inverse
    // radius u, the Schwarzschild null geodesic obeys u'' = 3u² - u.
    private static func trace(x: Double, y: Double) -> Hit? {
        let b = hypot(x, y)
        guard b > 0 else { return nil }
        let first = atan2(cosI, -y / b * sinI)
        let speed = 1 / b
        var ray = SIMD3(0, speed, 0)
        func derivative(_ s: SIMD3<Double>) -> SIMD3<Double> {
            // Integrate light travel time with the common observer distance
            // removed: d(t + r*)/dφ = 1 / (1/b + du/dφ).
            SIMD3(s.y, 3 * s.x * s.x - s.x, 1 / (speed + s.y))
        }
        // A ray can pass through the inner hole and see the far side again.
        // Stop at the first optically thick disk intersection.
        for order in 0 ..< 4 {
            let angle = order == 0 ? first : .pi
            let steps = Int(ceil(angle / 0.04))
            let h = angle / Double(steps)
            for _ in 0 ..< steps {
                let a = derivative(ray)
                let b = derivative(ray + a * (h / 2))
                let c = derivative(ray + b * (h / 2))
                let d = derivative(ray + c * h)
                ray += (a + (b + c) * 2 + d) * (h / 6)
                if ray.x >= 0.5 || (ray.y < 0 && ray.x < 1 / 40.0) { return nil }
            }
            let r = 1 / ray.x
            guard r >= 6 && r <= 40 else { continue }
            let phi = first + Double(order) * .pi
            let azimuth = atan2(sin(phi) * x / b, cos(phi) * sinI - sin(phi) * y / b * cosI)
            let delay = ray.z - (r + 2 * log(r / 2 - 1))
            // Frequency shift from circular motion, time dilation and gravity.
            let shift = sqrt(1 - 3 / r) / (1 + x * sinI / (r * sqrt(r)))
            return Hit(radius: r, azimuth: azimuth, delay: delay, shift: shift)
        }
        return nil
    }

    private struct Sample {
        let pixel: Int
        let phase, omega, temperature, spot: Double

        init(_ pixel: Int, _ hit: Hit) {
            self.pixel = pixel
            let r = hit.radius, x = sqrt(r), inner = sqrt(6.0), a = sqrt(3.0)
            omega = 1 / (r * x)
            phase = hit.azimuth + omega * hit.delay
            // Zero-torque relativistic thin disk, with its inner edge at 6M.
            let integral = x - inner - a / 2 * log((x - a) * (inner + a) / ((x + a) * (inner - a)))
            let flux = max(0, integral / (r * r * r * x * (1 - 3 / r)))
            temperature = 3400 * sqrt(sqrt(flux / 0.000115)) * hit.shift
            spot = 0.42 * exp(-0.16 * (r - 9) * (r - 9))
        }

        func light(at time: Double) -> SIMD3<Double> {
            let angle = phase - omega * time
            let hot = max(0, cos(angle))
            let fourth = hot * hot * hot * hot
            let temp = temperature * (1 + spot * fourth * fourth + 0.06 * sin(2 * angle))
            return spectrum[min(2000, Int(temp / 5))]
        }
    }

    // Three optical bands of a redshifted blackbody. Exposure and a soft
    // vignette keep the image legible on a translucent panel.
    private static let spectrum: [SIMD3<Double>] = (0 ... 2000).map { index in
        func band(_ nm: Double) -> Double {
            let k = 14_387_769 / nm
            return 40 * expm1(k / 6500) / expm1(k / Double(max(1, index * 5)))
        }
        return SIMD3(band(680), band(530), band(440))
    }

    // Share one render even when a launch races the initial warm-up.
    private static let frames = Task.detached(priority: .utility) { render() }

    static func warm() {
        _ = frames
    }

    private static func render() -> [CGImage] {
        var samples: [Sample] = []
        var alpha = [Double](repeating: 0, count: width * height)
        for pixel in alpha.indices {
            let x = Double(pixel % width) + 0.5 - Double(width) / 2
            let y = Double(height) / 2 - Double(pixel / width) - 0.5
            let t = min(1, max(0, 3.5 * (1 - hypot(2 * x / Double(width), 2 * y / Double(height)))))
            alpha[pixel] = 255 * t * t * (3 - 2 * t)
            guard t > 0 else { continue }
            for dx in [-0.25, 0.25] {
                for dy in [-0.25, 0.25] {
                    if let hit = trace(x: (x + dx) / Double(pixelsPerM), y: (y + dy) / Double(pixelsPerM) + 1) {
                        samples.append(Sample(pixel, hit))
                    }
                }
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        return (0 ..< frameCount).compactMap { frame in
            // Speed up the clock for display. Only the gas moves; the shadow
            // and the mapping between the observer and the disk are fixed.
            let cycle = 200.0
            let progress = Double(frame) / Double(frameCount)
            let time = (progress - 0.5) * cycle
            // Blend the continuation of the last orbit into the first quarter of the loop.
            let t = min(1, progress * 4)
            let blend = 1 - t * t * (3 - 2 * t)
            var radiance = [SIMD3<Double>](repeating: .zero, count: alpha.count)
            for sample in samples {
                var light = sample.light(at: time)
                if blend > 0 { light += (sample.light(at: time + cycle) - light) * blend }
                radiance[sample.pixel] += light
            }
            // Store premultiplied BGRA directly for the macOS compositor.
            var pixels = [UInt8](repeating: 0, count: alpha.count * 4)
            for i in alpha.indices {
                for channel in 0 ..< 3 {
                    let value = radiance[i][channel] / 4
                    pixels[4 * i + 2 - channel] = UInt8(alpha[i] * sqrt(value / (1 + value)))
                }
                pixels[4 * i + 3] = UInt8(alpha[i])
            }
            guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
            // No decode pointer; the provider owns all width × height BGRA pixels.
            return unsafe CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent,
            )
        }
    }

    @MainActor static func view(icon: NSImage) -> NSView {
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        let disk = CALayer()
        disk.frame = view.bounds
        disk.contentsScale = 2
        view.layer?.addSublayer(disk)
        // Clip the app icon just inside the photon ring. The rendered camera
        // is offset vertically by 1M from the center of the image.
        let opening = CALayer()
        let pointsPerM = CGFloat(pixelsPerM) / 2
        let radius = floor(3 * sqrt(3) * pointsPerM)
        opening.bounds = CGRect(x: 0, y: 0, width: 2 * radius, height: 2 * radius)
        opening.position = CGPoint(x: size.width / 2, y: size.height / 2 - pointsPerM)
        opening.cornerRadius = radius
        opening.masksToBounds = true
        let symbol = CALayer()
        symbol.frame = opening.bounds
        symbol.contents = icon.layerContents(forContentsScale: 2)
        symbol.contentsGravity = .resizeAspect
        opening.addSublayer(symbol)
        view.layer?.addSublayer(opening)
        Task.startUnstructured { [weak disk, weak symbol] in
            let images = await frames.value
            guard let disk, let symbol, !images.isEmpty else { return }
            disk.contents = images.last
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let motion = CAKeyframeAnimation(keyPath: "contents")
            motion.values = images
            motion.calculationMode = .discrete
            motion.duration = duration
            motion.repeatCount = .infinity
            disk.add(motion, forKey: "orbit")
            symbol.add(spiral(), forKey: "spiral")
        }
        return view
    }

    // Bring the icon back out of the center smoothly on each orbit.
    @MainActor private static func spiral() -> CAKeyframeAnimation {
        let spiral = CAKeyframeAnimation(keyPath: "transform")
        spiral.values = (0 ... 60).map { step in
            let t = CGFloat(step) / 60
            let reveal = min(1, t / 0.15)
            let pull = max(0, (t - 0.55) / 0.45)
            let remaining = reveal * (2 - reveal) * (1 - pull * pull)
            let angle = -2 * CGFloat.pi * (0.55 * t + pull * pull)
            let offset = (1.5 + 5 * sin(.pi * pull)) * remaining
            let scale = max(0.001, remaining * (0.95 + 0.05 * sin(2 * .pi * t)))
            let position = CATransform3DMakeTranslation(offset * cos(angle), offset * sin(angle), 0)
            let tilt = CATransform3DRotate(position, -2 * .pi * pull * pull, 0, 0, 1)
            return NSValue(caTransform3D: CATransform3DScale(tilt, scale, scale, 1))
        }
        spiral.duration = duration
        spiral.timeOffset = 0.15 * duration
        spiral.repeatCount = .infinity
        return spiral
    }
}
