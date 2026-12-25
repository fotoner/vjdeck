import Combine
import Foundation

/// The web importer's text and whether it shows; the text stays between showings.
///
/// It opens by itself for every web video the deck loads, from the playlist or a dropped link too:
/// a download takes seconds before its first progress, and nothing else on the deck says so.
@MainActor
final class DeckWebVideoImportModel: ObservableObject {
    @Published var urlText = ""
    @Published var isPresented = false {
        didSet { if !isPresented { openedForLoad = false } }
    }
    /// It opened by itself, so it also goes by itself once the load has ended.
    private var openedForLoad = false
    /// The load it has opened for. Closing it leaves it closed until that load fails or another starts.
    private var followedRequestID: UUID?
    private weak var player: PlayerViewModel?
    private var subscription: AnyCancellable?

    /// A cached video loads sooner than this, and the importer would only flash.
    static let openingDelay: TimeInterval = 0.3

    private enum Phase { case idle, active, failed }

    func follow(_ player: PlayerViewModel) {
        self.player = player
        subscription = player.$webVideoDownloadState
            .map { state -> Phase in
                if case .failed = state { return .failed }
                return state.isActive ? .active : .idle
            }
            .removeDuplicates()
            // A new load first cancels the last one: look when both are done.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
    }

    /// Editing the link of a failed load: the importer is the user's now.
    func beginEditing() { openedForLoad = false }

    private func update() {
        guard let player, let request = player.webVideoRequest else { return }
        switch player.webVideoDownloadState {
        case .idle:
            if openedForLoad { isPresented = false }
        case .failed:
            open(for: request)
        case .validating, .downloading, .processing:
            guard request.id != followedRequestID else { return }
            followedRequestID = request.id
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.openingDelay) { [weak self] in
                guard let self, let player = self.player, player.webVideoRequest?.id == request.id,
                      player.webVideoDownloadState.isActive else { return }
                self.open(for: request)
            }
        }
    }

    private func open(for request: WebVideoRequest) {
        // The importer's own load, or already open for this one.
        if isPresented, urlText == request.urlString { return }
        urlText = request.urlString
        openedForLoad = true
        isPresented = true
    }
}
