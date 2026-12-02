import AppKit
import BentoZipCore
import QuickLookUI
import SwiftUI

struct SingleEntryPreviewSection: View {
    @Environment(AppState.self) private var appState

    let node: FileNode
    @AppStorage("BentoZipPreviewLimitMB") private var previewLimitMB = 100
    @State private var previewURL: URL?
    @State private var isLoading = false
    @State private var exceedsLimit = false

    private struct PreviewKey: Equatable {
        let nodeID: UUID
        let archiveURL: URL?
        let password: String?
        let encoding: FilenameEncodingOption
        let limitMB: Int
    }

    private var taskKey: PreviewKey {
        PreviewKey(
            nodeID: node.id,
            archiveURL: appState.sourceArchiveURL,
            password: appState.archivePassword,
            encoding: appState.selectedEncoding,
            limitMB: previewLimitMB
        )
    }

    var body: some View {
        GeometryReader { geometry in
            if let previewURL {
                SystemInlinePreview(url: previewURL)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            } else {
                VStack(spacing: 8) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(nsImage: FileIconCache.icon(for: node))
                            .resizable()
                            .scaledToFit()
                            .frame(width: 80, height: 80)
                        if exceedsLimit {
                            Text("File exceeds the preview size limit.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: taskKey) {
            previewURL = nil
            exceedsLimit = previewLimitMB > 0 && node.size > Int64(previewLimitMB) * 1024 * 1024
            guard !exceedsLimit else {
                isLoading = false
                return
            }
            isLoading = true
            defer {
                if !Task.isCancelled {
                    isLoading = false
                }
            }
            do {
                let url = try await DragDropManager.shared.prepareForDragThrowing(
                    node.toFileEntry(),
                    sourceArchiveURL: appState.sourceArchiveURL,
                    password: appState.archivePassword,
                    encoding: appState.selectedEncoding.iconvName,
                    showTransfer: false
                )
                guard !Task.isCancelled else { return }
                previewURL = url
            } catch {
                guard !Task.isCancelled else { return }
                previewURL = nil
            }
        }
    }
}

private struct SystemInlinePreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSView {
        guard let view = QLPreviewView(frame: .zero, style: .compact) else {
            return NSView()
        }
        view.autostarts = true
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? QLPreviewView else { return }
        if (view.previewItem as? NSURL) != (url as NSURL) {
            view.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? QLPreviewView)?.close()
    }
}
