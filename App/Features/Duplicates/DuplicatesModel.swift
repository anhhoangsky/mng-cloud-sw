import Foundation
import MNGKit
import Observation

/// Duplicate browser: the server returns every group, while the sheet reveals
/// 30 at a time like `DUP_PAGE` in the PWA. The web drawer lets the owner pick
/// photos and delete them from the header; this model owns that selection and
/// the network mutation, while the view only renders it.
@MainActor
@Observable
final class DuplicatesModel {
    static let pageSize = 30

    enum State: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    let client: MNGAPIClient

    private(set) var state: State = .idle
    private(set) var groups: [DuplicateGroup] = []
    private(set) var stats = DuplicateStats()
    private(set) var shown = 0
    /// Photo ids picked in the drawer. The header shows their count and the
    /// delete button acts on them, matching `duplicate_selection` on the web.
    private(set) var selection: Set<Int64> = []
    private(set) var isDeleting = false
    /// Result of the last delete, shown inside the sheet because the shell's
    /// toast lives behind the presented sheet and would not be visible.
    private(set) var notice: String?
    private(set) var noticeIsError = false

    var onUnauthorized: (() -> Void)?
    var onToast: ((String) -> Void)?
    /// Reconciliation with the library/search/albums snapshots. The callbacks
    /// mirror `LibraryModel`'s delete fan-out so a photo removed here leaves
    /// every other screen too, and comes back there if the request fails.
    var onDeleteRemoved: ((UUID, Set<Int64>) -> Void)?
    var onDeleteRestored: ((UUID, Set<Int64>) -> Void)?
    var onDeleteSettled: ((UUID) -> Void)?

    @ObservationIgnored private var requestSeq = 0

    init(client: MNGAPIClient) {
        self.client = client
    }

    var visibleGroups: [DuplicateGroup] {
        Array(groups.prefix(shown))
    }

    var remaining: Int {
        max(0, groups.count - shown)
    }

    var errorMessage: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    var selectionCount: Int {
        selection.count
    }

    func isSelected(_ id: Int64) -> Bool {
        selection.contains(id)
    }

    /// Every item of the group is picked, which flips the group button to
    /// "Bỏ chọn nhóm" exactly like the web drawer.
    func isGroupSelected(_ group: DuplicateGroup) -> Bool {
        let ids = Set(group.items.map(\.item.id))
        return !ids.isEmpty && ids.isSubset(of: selection)
    }

    func toggle(_ id: Int64) {
        guard !isDeleting else { return }
        notice = nil
        if selection.remove(id) == nil {
            selection.insert(id)
        }
    }

    func toggleGroup(_ group: DuplicateGroup) {
        guard !isDeleting else { return }
        notice = nil
        let ids = Set(group.items.map(\.item.id))
        guard !ids.isEmpty else { return }
        if ids.isSubset(of: selection) {
            selection.subtract(ids)
        } else {
            selection.formUnion(ids)
        }
    }

    func clearNotice() {
        notice = nil
    }

    /// `open_duplicates`: every open reloads from scratch and resets paging.
    ///
    /// The previous result stays in place while the refresh is in flight.
    /// Clearing it up front used to empty the list the instant the sheet
    /// appeared for the second time, which left the old rows looking at a
    /// collection that no longer had those indexes.
    func load() async {
        requestSeq &+= 1
        let seq = requestSeq
        state = .loading
        selection.removeAll()
        notice = nil
        do {
            let data = try await client.duplicates()
            guard seq == requestSeq else { return }
            groups = data.groups
            stats = data.stats
            shown = min(data.groups.count, Self.pageSize)
            state = .ready
        } catch let error as APIError {
            guard seq == requestSeq, !Task.isCancelled else { return }
            if error.status == 401 {
                state = .idle
                onUnauthorized?()
                return
            }
            state = .failed(error.message)
        } catch {
            // Dismissing the sheet cancels the task. That cancellation is not
            // a failed refresh and must not overwrite the result.
            guard seq == requestSeq, !Task.isCancelled else { return }
            state = .failed(APIMessages.network)
        }
    }

    /// `expand_duplicates`: reveal the next 30 groups.
    func expand() {
        shown = min(shown + Self.pageSize, groups.count)
    }

    // MARK: - Delete

    /// Deletes every picked photo in chunks of four, like the web drawer.
    /// The groups update optimistically; failed ids go back into their groups
    /// and stay selected so the owner can retry without hunting for them.
    func deleteSelected() async {
        guard !isDeleting else { return }
        let ids = selection.sorted()
        guard !ids.isEmpty else { return }
        let token = UUID()
        let snapshot = groups
        let idSet = Set(ids)

        isDeleting = true
        selection.removeAll()
        notice = nil
        remove(ids: idSet)
        onDeleteRemoved?(token, idSet)

        var removed = 0
        var failed: [Int64] = []
        var unauthorized = false

        for start in stride(from: 0, to: ids.count, by: 4) {
            let end = min(start + 4, ids.count)
            let results = await deleteChunk(Array(ids[start..<end]))
            for (id, result) in results {
                switch result {
                case .success:
                    removed += 1
                case .failure(let error):
                    if error.status == 401 {
                        unauthorized = true
                    } else {
                        failed.append(id)
                    }
                }
            }
            if unauthorized { break }
        }

        isDeleting = false
        if unauthorized {
            onDeleteSettled?(token)
            onUnauthorized?()
            return
        }

        if failed.isEmpty {
            notice = Strings.duplicatesDeleted(ids.count)
            noticeIsError = false
            onToast?(Strings.duplicatesDeleted(ids.count))
        } else {
            let failedSet = Set(failed)
            let succeeded = idSet.subtracting(failedSet)
            // Rebuild from the snapshot: keep everything except the photos
            // that really left the cloud, then drop groups that no longer
            // have two photos to compare.
            groups = snapshot.compactMap { group in
                let items = group.items.filter { !succeeded.contains($0.item.id) }
                guard items.count > 1 else { return nil }
                return DuplicateGroup(
                    items: items,
                    similarity: group.similarity,
                    date: group.date
                )
            }
            shown = min(shown, groups.count)
            selection = failedSet
            let message = Strings.duplicatesDeletePartial(
                removed: removed,
                total: ids.count,
                failed: failed.count
            )
            notice = message
            noticeIsError = true
            onDeleteRestored?(token, failedSet)
            onToast?(message)
        }
        onDeleteSettled?(token)
    }

    private func remove(ids: Set<Int64>) {
        groups = groups.compactMap { group in
            let items = group.items.filter { !ids.contains($0.item.id) }
            guard items.count > 1 else { return nil }
            return DuplicateGroup(
                items: items,
                similarity: group.similarity,
                date: group.date
            )
        }
    }

    private func deleteChunk(
        _ ids: [Int64]
    ) async -> [(Int64, Result<DeleteResponse, APIError>)] {
        await withTaskGroup(
            of: (Int64, Result<DeleteResponse, APIError>).self
        ) { group in
            for id in ids {
                group.addTask { [client] in
                    do {
                        return (id, .success(try await client.deleteItem(id: id)))
                    } catch let error as APIError {
                        return (id, .failure(error))
                    } catch {
                        return (id, .failure(.network()))
                    }
                }
            }
            var results: [(Int64, Result<DeleteResponse, APIError>)] = []
            for await result in group {
                results.append(result)
            }
            return results
        }
    }
}
