import Foundation
import Metal

#if os(iOS)
import UIKit
import QuartzCore

@MainActor
final class Surface: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
}

@main
@MainActor
final class App: UIResponder, UIApplicationDelegate {
}

@MainActor
final class Scene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let controller = UIViewController()
        let surface = Surface()
        controller.view = surface
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = controller
        self.window = window
        window.makeKeyAndVisible()
        // Let UIKit commit the window before obtaining the first drawable.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.run(surface)
        }
    }

    private func run(_ surface: Surface) {
        let output = URL.documentsDirectory.appendingPathComponent("MobileRender")
        do {
            let probe = try Probe(output: output, resources: Bundle.main.bundleURL)
            let layer = surface.metalLayer
            layer.device = probe.device
            layer.pixelFormat = .bgra8Unorm
            layer.colorspace = probe.space.cgColorSpace
            layer.drawableSize = CGSize(width: surface.bounds.width * surface.contentScaleFactor,
                                        height: surface.bounds.height * surface.contentScaleFactor)
            try require(layer.drawableSize.width > 0 && layer.drawableSize.height > 0, "surface is not laid out")
            try probe.run { texture in
                guard let drawable = layer.nextDrawable() else { throw ProbeError.failed("drawable unavailable") }
                try probe.draw(texture, to: drawable.texture, drawable: drawable)
                probe.log.write("DRAWABLE SIZE \(drawable.texture.width)x\(drawable.texture.height)")
            }
        } catch {
            try? Data("FAILED \(error)\n".utf8).write(to: output.appendingPathComponent("failure.txt"))
        }
    }
}
#else
@main
struct MacProbe {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { throw ProbeError.failed("usage: MacProbe resources output") }
        try Probe(output: URL(fileURLWithPath: arguments[2]), resources: URL(fileURLWithPath: arguments[1])).run()
    }
}
#endif
