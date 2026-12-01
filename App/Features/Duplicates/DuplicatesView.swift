import MNGKit
import SwiftUI

/// Duplicate browser from Settings. Mirrors the web drawer: the header stays
/// fixed while the groups scroll, a tap picks a photo instead of opening it,
/// each group can be selected as a whole, and the picked photos can be deleted
/// from the cloud after a confirmation.
struct DuplicatesView: View {
    let model: ShellModel

    @Environment(\.dismiss) private var dismiss

    @State private var contentWidth: CGFloat = 390
    @State private var isConfirmingDelete = false

    private var duplicates: DuplicatesModel { model.duplicates }

    /// The web drawer uses 128 pt columns, and 104 pt below 520 px. Measuring
    /// the sheet is better than the size class: an iPhone in landscape is
    /// still compact but has room for the wider columns.
    private var columns: [GridItem] {
        let minimum: CGFloat = contentWidth > 0 && contentWidth <= 520 ? 104 : 128
        return [
            GridItem(.adaptive(minimum: minimum), spacing: 10, alignment: .top)
        ]
    }

    /// A stable row for the list. The old index-based `ForEach` could read a
    /// group that had already been replaced when the model started its
    /// second load, which is what crashed the sheet on a re-open.
    private struct GroupRow: Identifiable {
        let index: Int
        let group: DuplicateGroup

        var id: String {
            let first = group.items.first?.item.id ?? 0
            return "\(index)-\(first)-\(group.date)"
        }
    }

    private var rows: [GroupRow] {
        duplicates.visibleGroups.enumerated().map { offset, group in
            GroupRow(index: offset + 1, group: group)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                // A group card can hold dozens of thumbnails. Building all
                // thirty cards at once kept every thumbnail request (and its
                // decoded image) alive, which made the second open much
                // heavier than the first.
                LazyVStack(alignment: .leading, spacing: 16) {
                    content
                }
                .padding(16)
            }
            .background(Palette.bgGrouped)
            .background(widthReader)
            .safeAreaInset(edge: .top, spacing: 0) {
                selectionBar
            }
            .navigationTitle(Strings.duplicatesTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    deleteButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(Strings.close) { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(duplicates.isDeleting)
        .task {
            await duplicates.load()
        }
        .sensoryFeedback(.selection, trigger: duplicates.selection)
        .alert(
            Strings.duplicatesDeleteTitle(duplicates.selectionCount),
            isPresented: $isConfirmingDelete
        ) {
            Button(Strings.cancel, role: .cancel) {}
            Button(
                Strings.duplicatesDeleteConfirm(duplicates.selectionCount),
                role: .destructive
            ) {
                Task { await duplicates.deleteSelected() }
            }
        } message: {
            Text(Strings.duplicatesDeleteBody)
        }
    }

    private var widthReader: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { contentWidth = proxy.size.width }
                .onChange(of: proxy.size.width) { _, width in
                    contentWidth = width
                }
        }
    }

    /// Fixed drawer header, like `.dup-sheet .sheet-head`: the subtitle turns
    /// into the picked count and the delete button never scrolls away.
    private var selectionBar: some View {
        HStack(spacing: 8) {
            Text(
                duplicates.selectionCount == 0
                    ? Strings.duplicatesSubtitle
                    : Strings.duplicatesSelected(duplicates.selectionCount)
            )
            .font(Font.mng(12.5))
            .foregroundStyle(
                duplicates.selectionCount == 0 ? Palette.text3 : Palette.accent
            )
            .lineLimit(1)

            Spacer(minLength: 0)

            if duplicates.isDeleting || duplicates.state == .loading {
                ProgressView()
                    .controlSize(.small)
                    .tint(Palette.text3)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Palette.bgGrouped)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 0.5)
        }
    }

    private var deleteButton: some View {
        Button {
            guard duplicates.selectionCount > 0 else { return }
            isConfirmingDelete = true
        } label: {
            HStack(spacing: 5) {
                if duplicates.isDeleting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "trash")
                        .font(Font.mng(13, weight: .semibold))
                }
                Text(Strings.duplicatesDeleteAction(duplicates.selectionCount))
                    .font(Font.mng(14, weight: .semibold))
            }
        }
        .tint(Palette.danger)
        .disabled(duplicates.selectionCount == 0 || duplicates.isDeleting)
        .accessibilityHint(Strings.duplicatesDeleteBody)
    }

    @ViewBuilder
    private var content: some View {
        if duplicates.groups.isEmpty {
            switch duplicates.state {
            case .idle, .loading:
                emptyState(
                    icon: "magnifyingglass",
                    title: Strings.duplicatesLoadingTitle,
                    body: Strings.duplicatesLoadingBody
                )
            case .failed(let message):
                emptyState(
                    icon: "exclamationmark.triangle",
                    title: Strings.duplicatesErrorTitle,
                    body: message
                )
            case .ready:
                summaryRow
                noticeRow
                emptyState(
                    icon: "checkmark.circle",
                    title: Strings.duplicatesEmptyTitle,
                    body: Strings.duplicatesEmptyBody
                )
            }
        } else {
            summaryRow
            noticeRow

            if let message = duplicates.errorMessage {
                // The previous result stays readable while a refresh fails.
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(Font.mng(15))
                        .foregroundStyle(Palette.danger)
                    Text(message)
                        .font(Font.mng(12))
                        .foregroundStyle(Palette.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button(Strings.retry) {
                        Task { await duplicates.load() }
                    }
                    .font(Font.mng(13, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(
                    Palette.dangerSoft,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }

            ForEach(rows) { row in
                groupCard(index: row.index, group: row.group)
            }

            if duplicates.remaining > 0 {
                Button {
                    duplicates.expand()
                } label: {
                    Text(Strings.duplicateMore(duplicates.remaining))
                        .font(Font.mng(13, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(
                            Palette.accentSoft,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
    }

    private var summaryRow: some View {
        HStack(spacing: 8) {
            summary
            if duplicates.state == .loading {
                ProgressView()
                    .controlSize(.small)
                    .tint(Palette.text3)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var noticeRow: some View {
        if let notice = duplicates.notice {
            HStack(spacing: 10) {
                Image(
                    systemName: duplicates.noticeIsError
                        ? "exclamationmark.triangle"
                        : "checkmark.circle"
                )
                .font(Font.mng(14))
                .foregroundStyle(
                    duplicates.noticeIsError ? Palette.danger : Palette.accent
                )
                Text(notice)
                    .font(Font.mng(12))
                    .foregroundStyle(Palette.text2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button {
                    duplicates.clearNotice()
                } label: {
                    Image(systemName: "xmark")
                        .font(Font.mng(11, weight: .semibold))
                        .foregroundStyle(Palette.text3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Strings.close)
            }
            .padding(12)
            .background(
                duplicates.noticeIsError ? Palette.dangerSoft : Palette.accentSoft,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
    }

    private var summary: Text {
        let hashed = max(0, duplicates.stats.hashed)
        let total = max(0, duplicates.stats.total)
        let base = Text("\(MNGFormat.number(hashed))/\(MNGFormat.number(total))")
            .fontWeight(.semibold)
            + Text(Strings.duplicatesAnalyzedSuffix)
            + Text(MNGFormat.number(Int64(duplicates.groups.count)))
            .fontWeight(.semibold)
            + Text(Strings.duplicatesGroupSuffix)
        if hashed < total {
            return base + Text(Strings.duplicatesPendingHashes)
        }
        return base
    }

    private func groupCard(index: Int, group: DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            groupHeader(index: index, group: group)

            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(uniqueItems(of: group), id: \.item.id) { row in
                    duplicateThumb(item: row.item, group: group)
                }
            }
        }
        .padding(12)
        .background(
            Palette.bgElevated.opacity(0.6),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Palette.hairline, lineWidth: 0.5)
        }
    }

    /// One row on a wide sheet, two on a phone: the web lets the title wrap
    /// while the actions stay on the right, which a `ViewThatFits` reproduces
    /// without truncating "Chọn cả nhóm".
    private func groupHeader(index: Int, group: DuplicateGroup) -> some View {
        let title = HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Strings.duplicateGroupTitle(index))
                .font(Font.mng(14, weight: .semibold))
                .foregroundStyle(Palette.text)
            Text(
                Strings.duplicateGroupMeta(
                    count: group.items.count,
                    similarity: group.similarity
                )
            )
            .font(Font.mng(12))
            .foregroundStyle(Palette.text3)
        }
        .fixedSize(horizontal: true, vertical: false)

        let actions = HStack(spacing: 6) {
            groupAction(
                icon: "eye",
                title: Strings.duplicatesView,
                highlighted: false
            ) {
                guard !duplicates.isDeleting else { return }
                open(group.items.first?.item, in: group)
            }
            groupAction(
                icon: duplicates.isGroupSelected(group) ? "checkmark.circle" : nil,
                title: duplicates.isGroupSelected(group)
                    ? Strings.duplicateDeselectGroup
                    : Strings.duplicateSelectGroup,
                highlighted: duplicates.isGroupSelected(group)
            ) {
                duplicates.toggleGroup(group)
            }
        }
        .fixedSize(horizontal: true, vertical: false)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                title
                Spacer(minLength: 0)
                actions
            }
            VStack(alignment: .leading, spacing: 8) {
                title
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    actions
                }
            }
        }
    }

    private func groupAction(
        icon: String?,
        title: String,
        highlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(Font.mng(11, weight: .semibold))
                }
                Text(title)
                    .font(Font.mng(12, weight: .semibold))
            }
            .foregroundStyle(highlighted ? Palette.accent : Palette.text2)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                highlighted ? Palette.accentSoft : Palette.fill,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(duplicates.isDeleting)
    }

    /// A group should never list the same row twice, but the server is the
    /// source of truth for the hash clusters. Collapse a repeated id here so
    /// the grid never receives two identical identities.
    private func uniqueItems(of group: DuplicateGroup) -> [DuplicateItem] {
        var seen = Set<Int64>()
        return group.items.filter { seen.insert($0.item.id).inserted }
    }

    private func duplicateThumb(item: Item, group: DuplicateGroup) -> some View {
        let selected = duplicates.isSelected(item.id)
        return Button {
            duplicates.toggle(item.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Rectangle()
                    .fill(Palette.fill)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        ThumbnailView(
                            client: model.client,
                            path: item.thumbnailPath(size: 360),
                            fallbacks: item.thumbnailFallbackPaths
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(
                                selected ? Palette.accent : Palette.hairline,
                                lineWidth: selected ? 2 : 0.5
                            )
                    }
                    .overlay(alignment: .topTrailing) {
                        checkBadge(selected: selected)
                            .padding(8)
                    }

                Text(meta(item))
                    .font(Font.mng(11))
                    .foregroundStyle(Palette.text3)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(duplicates.isDeleting)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The picked photo wears an accent ring and a tick in the corner, the
    /// same pair the web drawer draws over `.dup-img`.
    private func checkBadge(selected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(selected ? Palette.accent : Color.white.opacity(0.18))
            Circle()
                .strokeBorder(Color.white, lineWidth: 2)
            Image(systemName: "checkmark")
                .font(Font.mng(10, weight: .bold))
                .foregroundStyle(.white)
                .opacity(selected ? 1 : 0)
        }
        .frame(width: 22, height: 22)
        .shadow(color: .black.opacity(0.28), radius: 1, y: 0.5)
        .opacity(selected ? 1 : 0)
        .scaleEffect(selected ? 1 : 0.75)
        .animation(.easeOut(duration: 0.16), value: selected)
        .allowsHitTesting(false)
    }

    private func meta(_ item: Item) -> String {
        var text = ""
        if item.width > 0, item.height > 0 {
            text = "\(item.width)x\(item.height)"
        }
        if item.size > 0 {
            text += " · " + MNGFormat.bytes(item.size)
        }
        return text
    }

    private func open(_ item: Item?, in group: DuplicateGroup) {
        guard let item else { return }
        let items = group.items.map(\.item)
        guard !items.isEmpty else { return }
        // The viewer is an overlay of the shell, not a presentation of this
        // sheet. Asking the shell to open it after `onDismiss` avoids racing
        // a dismissal animation, which is the other half of the second-open
        // failure.
        model.deferViewerOpen(items: items, id: item.id)
        dismiss()
    }

    private func emptyState(icon: String, title: String, body: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(Font.mng(28, weight: .regular))
                .foregroundStyle(Palette.text4)
                .padding(.bottom, 2)
            Text(title)
                .font(Font.mng(14, weight: .semibold))
                .foregroundStyle(Palette.text)
            Text(body)
                .font(Font.mng(12))
                .foregroundStyle(Palette.text3)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 34)
        .padding(.bottom, 40)
    }
}
