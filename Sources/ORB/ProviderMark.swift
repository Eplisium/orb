import AppKit
import ORBDesign
import SwiftUI

/// Only look up bundled artwork by a closed list of authors. Browsing a
/// model never sends its name or provider to a remote icon service.
@MainActor
struct ProviderMark: View {
    let provider: String
    let fallback: String
    var size: CGFloat = 28

    static let assets = [
        "anthropic": "anthropic", "deepseek": "deepseek", "google": "google",
        "meta-llama": "meta", "mistralai": "mistralai", "moonshotai": "moonshotai",
        "nvidia": "nvidia", "perplexity": "perplexity", "qwen": "qwen", "z-ai": "zdotai",
    ]
    private static var cache: [String: NSImage] = [:]

    static func image(for provider: String) -> NSImage? {
        let author = provider.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "~"))
        guard let name = assets[author] else { return nil }
        if let cached = cache[name] { return cached }
        // The signed app ships SwiftPM bundles under Contents/Resources.
        let bundle: Bundle
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let url = Bundle.main.url(forResource: "ORB_ORB", withExtension: "bundle"),
                let resourceBundle = Bundle(url: url)
            else { return nil }
            bundle = resourceBundle
        } else {
            bundle = .module
        }
        guard let url = bundle.url(forResource: name, withExtension: "svg", subdirectory: "ProviderMarks"),
            let image = NSImage(contentsOf: url)
        else { return nil }
        image.isTemplate = true
        cache[name] = image
        return image
    }

    var body: some View {
        Group {
            if let mark = Self.image(for: provider) {
                Image(nsImage: mark).resizable().scaledToFit().padding(size * 0.18)
            } else {
                Text(fallback).font(ORBFont.body.weight(.semibold)).lineLimit(1)
            }
        }
        .foregroundStyle(.primary)
        .frame(width: size, height: size)
        .background(.orbSurface(0.055), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .help(provider)
        .accessibilityHidden(true)
    }
}
