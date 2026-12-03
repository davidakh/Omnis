import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// An image or file the user attached to a question, already read: the text is ready the
/// moment it's picked, so asking doesn't wait on it.
struct AskAttachment: Identifiable, Sendable {
    enum Kind: Sendable { case image, file }

    let id = UUID()
    let name: String
    let kind: Kind
    /// Sent to models that accept images.
    var image: CGImage?
    /// A file's contents, or the words recognized in an image.
    var text: String
    /// What an image shows, written for models that can't see it (see `ScreenContextProvider.describe`).
    var description: String?
}

enum AttachmentError: LocalizedError {
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let name): String(localized: "Couldn't read \(name).")
        }
    }
}

/// Reads attachments: images are scaled to what the models take and their text recognized;
/// documents (PDF, text, Rich Text, Word, web pages, code) are turned into plain text.
nonisolated enum AttachmentLoader {
    static let allowedTypes: [UTType] = [.image, .pdf, .text, .rtf, .rtfd, .html, .json, .xml, .sourceCode, .commaSeparatedText]
        + [UTType("org.openxmlformats.wordprocessingml.document"), UTType("com.microsoft.word.doc")].compactMap { $0 }

    /// Matches the size screenshots are captured at; anything larger is downscaled anyway.
    private static let maxPixelDimension = 1568
    /// Far more than any answer reads; the rest is cut when the prompt is assembled.
    private static let maxCharacters = 200_000

    static func load(_ url: URL) async throws -> AskAttachment {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let type = UTType(filenameExtension: url.pathExtension) ?? .data

        if type.conforms(to: .image) {
            guard let image = thumbnail(of: url) else { throw AttachmentError.unreadable(name) }
            let text = (try? await ScreenContextProvider.recognizeText(in: image)) ?? ""
            return AskAttachment(name: name, kind: .image, image: image, text: text)
        }
        guard let text = text(of: url, type: type), !text.isEmpty else { throw AttachmentError.unreadable(name) }
        return AskAttachment(name: name, kind: .file, text: String(text.prefix(maxCharacters)))
    }

    private static func thumbnail(of url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func text(of url: URL, type: UTType) -> String? {
        if type.conforms(to: .pdf) {
            return PDFDocument(url: url)?.string
        }
        if type.conforms(to: .rtf) || type.conforms(to: .rtfd) || type.conforms(to: .html)
            || type.identifier.contains("word") {
            return (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

/// The attachments waiting to go with the next question in one field, picked with the
/// attach button.
@Observable
final class AttachmentTray {
    private(set) var items: [AskAttachment] = []
    /// Files still being read.
    private(set) var loading = 0
    /// Why the last file couldn't be attached, shown until the next pick.
    private(set) var problem: String?

    var isEmpty: Bool { items.isEmpty && loading == 0 }
    var isLoading: Bool { loading > 0 }

    /// Asked when something's attached but nothing's typed.
    static var defaultQuestion: String { String(localized: "Take a look at this.") }

    /// Opens the file picker above the surface and reads what's chosen.
    func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = AttachmentLoader.allowedTypes
        panel.message = String(localized: "Choose images or files to ask about")
        // The surface floats at status-bar level; the picker has to come out above it.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        NSApp.activate()
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            self?.add(panel.urls)
        }
    }

    func add(_ urls: [URL]) {
        problem = nil
        for url in urls {
            loading += 1
            Task {
                do {
                    let attachment = try await AttachmentLoader.load(url)
                    withAnimation(SurfaceMotion.content) { items.append(attachment) }
                } catch {
                    problem = error.localizedDescription
                }
                loading -= 1
            }
        }
    }

    func remove(_ id: AskAttachment.ID) {
        withAnimation(SurfaceMotion.content) { items.removeAll { $0.id == id } }
    }

    /// Hands over everything attached and empties the tray, for sending.
    func take() -> [AskAttachment] {
        defer { items = []; problem = nil }
        return items
    }
}

/// The attachments waiting in a tray, as removable chips: a thumbnail or document icon and
/// the name, and a spinner for files still being read.
struct AttachmentChips: View {
    let tray: AttachmentTray

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(tray.items) { item in
                        AttachmentChip(attachment: item) { tray.remove(item.id) }
                            .transition(.blurReplace)
                    }
                    if tray.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 28, height: 28)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
            }
            .scrollIndicators(.hidden)
            if let problem = tray.problem {
                Text(problem)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }
}

/// One attachment: its thumbnail (or a document icon) and name, removable when `onRemove` is set.
struct AttachmentChip: View {
    let attachment: AskAttachment
    var onRemove: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let image = attachment.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .frame(width: 20, height: 20)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            Text(attachment.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 120)

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 16, height: 16)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Remove"))
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, onRemove == nil ? 10 : 6)
        .frame(height: 28)
        .background(.ultraThinMaterial, in: Capsule())
    }
}
