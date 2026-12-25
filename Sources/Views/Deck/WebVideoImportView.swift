import AppKit
import SwiftUI

struct WebVideoImportView: View {
    @ObservedObject var playerViewModel: PlayerViewModel
    @Binding var urlText: String
    @Binding var isPresented: Bool
    /// The link of a failed load is about to be edited.
    var onEdit: () -> Void = {}

    /// Asks the URL field to take the keyboard; the field clears it once it has.
    @State private var urlFieldFocusRequested = false
    @State private var submittedRequest = false

    private var state: WebVideoDownloadState {
        playerViewModel.webVideoDownloadState
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: stateIcon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(stateColor)
                .frame(width: 18)

            sceneContent

            switch state {
            case .validating, .downloading, .processing:
                Button {
                    submittedRequest = false
                    playerViewModel.cancelWebVideoLoad()
                } label: {
                    Text("Cancel")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            case .failed:
                Button("Retry", action: submit)
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.cyan)
                    .keyboardShortcut(.defaultAction)
            case .idle:
                Button("Load", action: submit)
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.cyan)
                    .keyboardShortcut(.defaultAction)
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isPresented = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(WebBrowserToolbarButtonStyle(width: 20, height: 20))
            .help("Close")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(height: 42)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        }
        .onAppear {
            submittedRequest = state.isActive
            if !state.isActive {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    // Only while the field shows: a request with no field would wait for the next one.
                    guard isPresented, state == .idle else { return }
                    urlFieldFocusRequested = true
                }
            }
        }
        .onChange(of: state) { previous, current in
            if previous.isActive, current == .idle, submittedRequest {
                submittedRequest = false
                withAnimation(.easeInOut(duration: 0.18)) {
                    isPresented = false
                }
            } else if case .failed = current {
                submittedRequest = false
            }
        }
    }

    @ViewBuilder
    private var sceneContent: some View {
        switch state {
        case .idle:
            urlField
        case .validating:
            inlineStatus(label: "Checking video…")
        case .downloading(let progress):
            HStack(spacing: 7) {
                if let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .tint(.cyan)
                        .frame(width: 70)
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading…")
                        .font(.system(size: 10))
                }
                if let details = progressDetails(progress) {
                    Text(details)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .processing:
            inlineStatus(label: "Finalizing video…")
        case .failed(let message):
            HStack(spacing: 6) {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(message)

                Button {
                    onEdit()
                    playerViewModel.cancelWebVideoLoad()
                    Task { @MainActor in
                        await Task.yield()
                        urlFieldFocusRequested = true
                    }
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(WebBrowserToolbarButtonStyle(width: 20, height: 20))
                .help("Edit URL")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var urlField: some View {
        URLTextField(placeholder: "Paste Online Video URL", text: $urlText,
                     focusRequested: $urlFieldFocusRequested, onSubmit: submit)
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            }
    }

    private func inlineStatus(label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stateIcon: String {
        if case .failed = state { return "exclamationmark.triangle.fill" }
        return "globe"
    }

    private var stateColor: Color {
        if case .failed = state { return .red }
        return .cyan
    }

    private func progressDetails(_ progress: WebVideoProgress) -> String? {
        var components: [String] = []
        if let downloaded = progress.downloadedBytes {
            if let total = progress.totalBytes {
                components.append("\(Self.byteCount(downloaded)) / \(Self.byteCount(total))")
            } else {
                components.append(Self.byteCount(downloaded))
            }
        }
        if let speed = progress.bytesPerSecond,
           speed > 0,
           let speedBytes = Int64(exactly: speed.rounded(.towardZero)) {
            components.append("\(Self.byteCount(speedBytes))/s")
        }
        if let eta = progress.etaSeconds, eta >= 0 {
            components.append("ETA \(TimeFormatter.format(seconds: Double(eta)))")
        }
        return components.isEmpty ? nil : components.joined(separator: "  •  ")
    }

    private func submit() {
        let value = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !state.isActive else { return }
        urlText = value
        if case .failed = state, value == playerViewModel.webVideoRequest?.urlString {
            submittedRequest = playerViewModel.retryWebVideoLoad()
        } else {
            submittedRequest = playerViewModel.startWebVideoLoad(urlString: value)
        }
    }

    private static func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

/// A one-line AppKit text field. SwiftUI's `TextField` below 13 pt draws its text 1 pt lower
/// than while editing, so the text jumps up as the field takes the keyboard; AppKit's own
/// field draws it in the same place either way.
private struct URLTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var focusRequested: Bool
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 11)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byClipping
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        guard focusRequested else { return }
        // On the next turn: SwiftUI state can't change during a view update, and a field it
        // has just made joins the window only after this call.
        DispatchQueue.main.async {
            field.window?.makeFirstResponder(field)
            focusRequested = false
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        // An editable field has no width of its own (its intrinsic width is -1).
        CGSize(width: proposal.width ?? 0, height: nsView.intrinsicContentSize.height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: URLTextField

        init(parent: URLTextField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.onSubmit()
            return true
        }
    }
}
