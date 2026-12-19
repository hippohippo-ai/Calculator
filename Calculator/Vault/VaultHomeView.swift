import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Encrypted gallery home: three categories, custom folders, grid/list, sorting,
/// multi-selection export, imports, and swipe-right lock back to the calculator.
struct VaultHomeView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var repository: VaultRepository

    @State private var currentCategory: VaultCategory = .video
    @State private var openedFolderID: UUID?
    @State private var isSelecting = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var selectedFolderIDs: Set<UUID> = []

    @AppStorage("vault.displayMode.v1") private var displayModeRaw: String = VaultDisplayMode.grid.rawValue
    @AppStorage("vault.sortOrder.v1") private var sortOrderRaw: String = VaultSortOrder.newestFirst.rawValue

    @State private var activeSheet: VaultSheet?
    @State private var pendingExportStart: ExportStartRequest?
    @State private var searchText = ""
    @State private var isSearchActive = false
    @FocusState private var isSearchFocused: Bool
    @State private var showFileImporter = false
    @State private var photoModal: PhotoModal?
    @State private var quickActionsFrame: CGRect = .zero

    // MARK: - Body

    var body: some View {
        ZStack {
            AppTheme.background
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)

                // Keep the search field outside the scroll view so it stays visible and
                // focusable even when the list is scrolled down.
                if isSearchActive || !searchText.isEmpty {
                    searchBar
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if appModel.isDefaultGalleryPassword {
                            DefaultPasswordBanner {
                                activeSheet = .settings
                            }
                        }

                        if openedFolder == nil {
                            rootContent
                        } else {
                            folderContent
                        }

                        hintFooter
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)

                bottomArea
            }
        }
        .background(
            GallerySwipeGestureView(
                isEnabled: galleryNavigationAllowed,
                shouldIgnoreStart: { point in quickActionsFrame.contains(point) },
                onSwipeRight: { handleGallerySwipeRight() }
            )
            .allowsHitTesting(false)
        )
        .onPreferenceChange(QuickActionsFramePreferenceKey.self) { frame in
            quickActionsFrame = frame
        }
        .fullScreenCover(item: $photoModal) { modal in
            switch modal {
            case .viewer(let item, let items):
                SecureMediaViewer(items: items, initialItem: item)
                    .environmentObject(appModel)
            case .editor(let item):
                PhotoEditorView(item: item)
                    .environmentObject(appModel)
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            handleActiveSheetDismissed()
        }) { sheet in
            sheetContent(sheet)
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImportResult(result)
        }
        .onChange(of: appModel.categoryFocusRequest) { _, request in
            guard let request = request else { return }
            currentCategory = request.category
            openedFolderID = nil
            closeSearch()
            endSelection()
        }
        .onChange(of: repository.folders) { _, folders in
            if let id = openedFolderID, !folders.contains(where: { $0.id == id }) {
                openedFolderID = nil
            }
            let valid = Set(folders.map { $0.id })
            if !selectedFolderIDs.isSubset(of: valid) {
                selectedFolderIDs.formIntersection(valid)
            }
        }
        .onChange(of: repository.items) { _, items in
            let valid = Set(items.map { $0.id })
            if !selectedItemIDs.isSubset(of: valid) {
                selectedItemIDs.formIntersection(valid)
            }
        }
    }

    // MARK: - Derived data

    private var displayMode: VaultDisplayMode {
        VaultDisplayMode(rawValue: displayModeRaw) ?? .grid
    }

    private var sortOrder: VaultSortOrder {
        VaultSortOrder(rawValue: sortOrderRaw) ?? .newestFirst
    }

    private var openedFolder: VaultFolder? {
        guard let id = openedFolderID else { return nil }
        return repository.folders.first { $0.id == id }
    }

    private var categoryFolders: [VaultFolder] {
        let custom = repository.folders.filter { $0.category == currentCategory && !$0.isDefault }
        return sortFolders(custom)
    }

    private var defaultFolder: VaultFolder? {
        repository.defaultFolder(for: currentCategory)
    }

    private var rootLooseItems: [VaultItem] {
        guard let defaultID = defaultFolder?.id else { return [] }
        return sortItems(repository.items.filter { $0.category == currentCategory && $0.folderID == defaultID })
    }

    private var folderItems: [VaultItem] {
        guard let folder = openedFolder else { return [] }
        return sortItems(repository.items.filter { $0.category == currentCategory && $0.folderID == folder.id })
    }

    private var filteredCategoryFolders: [VaultFolder] {
        filterFolders(categoryFolders)
    }

    private var filteredRootLooseItems: [VaultItem] {
        filterItems(rootLooseItems)
    }

    private var filteredFolderItems: [VaultItem] {
        filterItems(folderItems)
    }

    private var visibleItems: [VaultItem] {
        openedFolder == nil ? filteredRootLooseItems : filteredFolderItems
    }

    private var visibleFoldersForSelection: [VaultFolder] {
        openedFolder == nil ? filteredCategoryFolders : []
    }

    private func filterItems(_ items: [VaultItem]) -> [VaultItem] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return items }
        return items.filter { item in
            item.displayName.localizedCaseInsensitiveContains(keyword)
                || (item.lensTag?.localizedCaseInsensitiveContains(keyword) ?? false)
        }
    }

    private func filterFolders(_ folders: [VaultFolder]) -> [VaultFolder] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return folders }
        return folders.filter { $0.name.localizedCaseInsensitiveContains(keyword) }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppTheme.tertiaryLabel)
                TextField("搜索", text: $searchText)
                    .font(.system(size: 14))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isSearchFocused)
                    .submitLabel(.search)
                    // Keep the active filter visible but read-only while selecting so hidden
                    // selected items can never be toggled by an edited keyword.
                    .disabled(isSelecting)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(AppTheme.tertiaryLabel)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !isSelecting {
                Button("取消") {
                    closeSearch()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .buttonStyle(.plain)
            }
        }
        .onAppear {
            if isSearchActive {
                isSearchFocused = true
            }
        }
    }

    private var searchEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 22, weight: .regular))
                .foregroundColor(AppTheme.tertiaryLabel)
            Text("无匹配结果")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
            Button("清除搜索") {
                searchText = ""
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(AppTheme.accent)
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    private var hasContent: Bool {
        if openedFolder != nil {
            return !folderItems.isEmpty
        }
        return !(categoryFolders.isEmpty && rootLooseItems.isEmpty)
    }

    private var headerTitle: String {
        openedFolder?.name ?? currentCategory.title
    }

    private var headerSubtitle: String {
        if openedFolder != nil {
            return "\(currentCategory.title) · \(filteredFolderItems.count) 项"
        }
        return "\(filteredCategoryFolders.count + filteredRootLooseItems.count) 项"
    }

    @ViewBuilder
    private var hintFooter: some View {
        if !isSelecting {
            Text(openedFolder == nil ? "右滑返回计算器并锁定" : "右滑返回上一级文件夹")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(AppTheme.tertiaryLabel)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 4) {
            if openedFolder != nil {
                Button {
                    openedFolderID = nil
                    closeSearch()
                    endSelection()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .bold))
                        Text("图库")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(AppTheme.accent)
                    .frame(height: 42)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回图库")
                .padding(.trailing, 2)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(headerTitle)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(AppTheme.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(headerSubtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isSelecting {
                Button(allVisibleSelected ? "取消全选" : "全选") {
                    selectAllVisible()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .buttonStyle(.plain)
                .disabled(visibleItems.isEmpty && visibleFoldersForSelection.isEmpty)
                .padding(.horizontal, 4)

                Button("完成") {
                    endSelection()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .buttonStyle(.plain)
                .padding(.horizontal, 4)
            } else {
                if hasContent {
                    headerIconButton(
                        systemName: "magnifyingglass",
                        label: "搜索",
                        tint: isSearchActive ? AppTheme.accent : AppTheme.secondaryLabel
                    ) {
                        toggleSearch()
                    }

                    layoutSortMenu
                }

                if openedFolder == nil {
                    headerIconButton(
                        systemName: "gearshape.fill",
                        label: "设置",
                        tint: AppTheme.accent
                    ) {
                        activeSheet = .settings
                    }
                }

                if hasContent {
                    Button {
                        beginSelection()
                    } label: {
                        Text("选择")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(AppTheme.accent)
                            .frame(height: 42)
                            .padding(.horizontal, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func headerIconButton(systemName: String, label: String, tint: Color = AppTheme.secondaryLabel, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(tint)
                .frame(width: 42, height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var layoutSortMenu: some View {
        Menu {
            Picker(
                "显示方式",
                selection: Binding(
                    get: { displayMode },
                    set: { displayModeRaw = $0.rawValue }
                )
            ) {
                Label("网格", systemImage: "square.grid.2x2").tag(VaultDisplayMode.grid)
                Label("列表", systemImage: "list.bullet").tag(VaultDisplayMode.list)
            }
            Picker(
                "排序方式",
                selection: Binding(
                    get: { sortOrder },
                    set: { sortOrderRaw = $0.rawValue }
                )
            ) {
                ForEach(VaultSortOrder.allCases) { order in
                    Label(order.title, systemImage: order.systemImage).tag(order)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(AppTheme.secondaryLabel)
                .frame(width: 42, height: 42)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("显示与排序")
    }

    private func toggleSearch() {
        if isSearchActive {
            isSearchFocused = true
        } else {
            isSearchActive = true
        }
    }

    private func closeSearch() {
        searchText = ""
        isSearchActive = false
        isSearchFocused = false
    }

    private var quickActionsRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                utilityIconButton(systemName: "folder.badge.plus", label: "新建文件夹") {
                    activeSheet = .folderEditor(.create(category: currentCategory))
                }
                Menu {
                    Button {
                        activeSheet = .photoPicker
                    } label: {
                        Label("从相册导入", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("从文件导入", systemImage: "doc.badge.plus")
                    }
                } label: {
                    utilityIconLabel(systemName: "plus", badge: nil, tint: AppTheme.accent)
                }
                .accessibilityLabel("导入")
                utilityIconButton(
                    systemName: "trash",
                    label: "最近删除",
                    badge: repository.trashedItems.isEmpty ? nil : repository.trashedItems.count,
                    tint: repository.trashedItems.isEmpty ? AppTheme.secondaryLabel : AppTheme.orange
                ) {
                    activeSheet = .trash
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: QuickActionsFramePreferenceKey.self,
                        value: proxy.frame(in: .global)
                    )
                }
            )
            Spacer(minLength: 0)
            utilityIconButton(systemName: "lock.fill", label: "锁定", tint: AppTheme.orange) {
                appModel.lockVaultNow()
            }
        }
    }

    private func utilityIconButton(
        systemName: String,
        label: String,
        badge: Int? = nil,
        tint: Color = AppTheme.secondaryLabel,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            utilityIconLabel(systemName: systemName, badge: badge, tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func utilityIconLabel(systemName: String, badge: Int?, tint: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(tint)
            .frame(width: 36, height: 36)
            .background(AppTheme.card)
            .clipShape(Circle())
            .overlay(alignment: .topTrailing) {
                if let badge = badge, badge > 0 {
                    Text(badge > 99 ? "99+" : "\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(AppTheme.orange)
                        .clipShape(Capsule())
                        .offset(x: 3, y: -3)
                }
            }
            .frame(width: 42, height: 42)
            .contentShape(Rectangle())
    }

    // MARK: - Root & folder content

    @ViewBuilder
    private var rootContent: some View {
        let isEmpty = categoryFolders.isEmpty && rootLooseItems.isEmpty
        if !isSelecting, !isEmpty {
            quickActionsRow
        }

        if isEmpty {
            VaultEmptyStateView(
                category: currentCategory,
                isInsideFolder: false,
                onImportPhotos: { activeSheet = .photoPicker },
                onImportFiles: { showFileImporter = true },
                onCreateFolder: { activeSheet = .folderEditor(.create(category: currentCategory)) }
            )
        } else if filteredCategoryFolders.isEmpty, filteredRootLooseItems.isEmpty {
            searchEmptyState
        } else {
            if !filteredCategoryFolders.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    VaultSectionHeader(title: "文件夹", count: filteredCategoryFolders.count)
                    foldersView(filteredCategoryFolders)
                }
            }

            if !filteredRootLooseItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if !filteredCategoryFolders.isEmpty {
                        VaultSectionHeader(title: "文件", count: filteredRootLooseItems.count)
                    }
                    itemsView(filteredRootLooseItems)
                }
            }
        }
    }

    @ViewBuilder
    private var folderContent: some View {
        if !isSelecting, !folderItems.isEmpty {
            quickActionsRow
        }

        if folderItems.isEmpty {
            VaultEmptyStateView(
                category: currentCategory,
                isInsideFolder: true,
                onImportPhotos: { activeSheet = .photoPicker },
                onImportFiles: { showFileImporter = true },
                onCreateFolder: {}
            )
        } else if filteredFolderItems.isEmpty {
            searchEmptyState
        } else {
            itemsView(filteredFolderItems)
        }
    }

    // MARK: - Items

    @ViewBuilder
    private func itemsView(_ items: [VaultItem]) -> some View {
        if displayMode == .grid {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 100), spacing: 10, alignment: .top)],
                alignment: .leading,
                spacing: 14
            ) {
                ForEach(items) { item in
                    gridItemCell(item)
                }
            }
            .padding(.horizontal, 1)
        } else {
            LazyVStack(spacing: 8) {
                ForEach(items) { item in
                    listItemRow(item)
                }
            }
        }
    }

    private func gridItemCell(_ item: VaultItem) -> some View {
        let selected = selectedItemIDs.contains(item.id)
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay(
                        VaultThumbnailView(item: item, repository: repository, cornerRadius: 14)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(alignment: .bottomLeading) {
                        MediaKindBadge(item: item)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                isSelecting && selected ? AppTheme.accent : Color.white.opacity(0.07),
                                lineWidth: isSelecting && selected ? 2.5 : 0.8
                            )
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .onTapGesture {
                        handleItemTap(item)
                    }
                // The menu is a sibling above the tappable thumbnail so tapping the
                // ellipsis never also opens or selects the item underneath.
                if isSelecting {
                    SelectionCircle(isSelected: selected)
                        .padding(7)
                        .allowsHitTesting(false)
                } else {
                    Menu {
                        itemMenu(item)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.6))
                    }
                    .padding(7)
                    .accessibilityLabel("更多操作")
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(item.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(AppTheme.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(VaultFormat.fileSize(item.fileSize)) · \(VaultFormat.compactDate(item.createdAt))")
                    .font(.system(size: 10))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                handleItemTap(item)
            }
        }
        .contextMenuIf(!isSelecting) {
            itemMenu(item)
        }
    }

    private func listItemRow(_ item: VaultItem) -> some View {
        let selected = selectedItemIDs.contains(item.id)
        return HStack(spacing: 6) {
            HStack(spacing: 12) {
                VaultThumbnailView(item: item, repository: repository, cornerRadius: 10)
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayName)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(AppTheme.label)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(listSubtitle(for: item))
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                handleItemTap(item)
            }

            if isSelecting {
                SelectionCircle(isSelected: selected)
                    .padding(.trailing, 4)
            } else {
                Menu {
                    itemMenu(item)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .frame(width: 30, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("更多操作")
            }
        }
        .padding(.vertical, 9)
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelecting && selected ? AppTheme.accent : Color.clear, lineWidth: 2)
        )
        .contextMenuIf(!isSelecting) {
            itemMenu(item)
        }
    }

    private func listSubtitle(for item: VaultItem) -> String {
        var parts = [
            VaultFormat.fileSize(item.fileSize),
            VaultFormat.compactDate(item.createdAt)
        ]
        if item.mediaKind == .video,
           let duration = item.durationSeconds.flatMap({ VaultFormat.duration($0) }) {
            parts.append(duration)
        }
        if item.mediaKind == .photo, item.isEdited {
            parts.append("已编辑")
        } else if item.mediaKind == .photo, item.isLivePhoto {
            parts.append("LIVE")
        }
        if let lensTag = item.lensTag, !lensTag.isEmpty {
            parts.append(lensTag)
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func itemMenu(_ item: VaultItem) -> some View {
        Button {
            openItem(item)
        } label: {
            Label(item.mediaKind == .document ? "快速查看" : "打开", systemImage: "eye")
        }
        Button {
            activeSheet = .itemRenamer(item)
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        if item.mediaKind == .photo {
            Button {
                photoModal = .editor(item)
            } label: {
                Label("编辑", systemImage: "crop.rotate")
            }
        }
        if item.mediaKind == .photo {
            Button {
                confirmRevertEditedPhoto(item)
            } label: {
                Label("恢复原图", systemImage: "arrow.uturn.backward.circle")
            }
            .disabled(!item.isEdited)
        }
        Button {
            exportSingleItem(item)
        } label: {
            Label("导出", systemImage: "lock.doc")
        }
        Button {
            activeSheet = .move(
                MoveItemRequest(
                    itemIDs: [item.id],
                    category: item.category,
                    currentFolderID: item.folderID
                )
            )
        } label: {
            Label("移动到文件夹…", systemImage: "folder")
        }
        Button(role: .destructive) {
            confirmDeleteItems(Set([item.id]))
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    // MARK: - Folders

    @ViewBuilder
    private func foldersView(_ folders: [VaultFolder]) -> some View {
        if displayMode == .grid {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150), spacing: 10, alignment: .top)],
                alignment: .leading,
                spacing: 12
            ) {
                ForEach(folders) { folder in
                    folderGridCard(folder)
                }
            }
        } else {
            LazyVStack(spacing: 8) {
                ForEach(folders) { folder in
                    folderListRow(folder)
                }
            }
        }
    }

    private func folderGridCard(_ folder: VaultFolder) -> some View {
        let selected = selectedFolderIDs.contains(folder.id)
        return ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(AppTheme.orange)
                    Spacer(minLength: 0)
                    Color.clear
                        .frame(width: 28, height: 28)
                }
                Spacer(minLength: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(repository.itemCount(inFolder: folder.id)) 项")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onTapGesture {
                handleFolderTap(folder)
            }

            if isSelecting {
                SelectionCircle(isSelected: selected)
                    .padding(9)
            } else {
                Menu {
                    folderMenu(folder)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .frame(width: 28, height: 28)
                        .background(AppTheme.elevated)
                        .clipShape(Circle())
                }
                .padding(8)
                .accessibilityLabel("文件夹操作")
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isSelecting && selected ? AppTheme.accent : Color.clear, lineWidth: 2.5)
                .allowsHitTesting(false)
        )
        .contextMenuIf(!isSelecting) {
            folderMenu(folder)
        }
    }

    private func folderListRow(_ folder: VaultFolder) -> some View {
        let selected = selectedFolderIDs.contains(folder.id)
        return HStack(spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(AppTheme.orange)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.orange.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(AppTheme.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(repository.itemCount(inFolder: folder.id)) 项")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                handleFolderTap(folder)
            }

            if isSelecting {
                SelectionCircle(isSelected: selected)
                    .padding(.trailing, 4)
            } else {
                Menu {
                    folderMenu(folder)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .frame(width: 30, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("文件夹操作")
            }
        }
        .padding(.vertical, 9)
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelecting && selected ? AppTheme.accent : Color.clear, lineWidth: 2)
        )
        .contextMenuIf(!isSelecting) {
            folderMenu(folder)
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: VaultFolder) -> some View {
        Button {
            openedFolderID = folder.id
            closeSearch()
            endSelection()
        } label: {
            Label("打开文件夹", systemImage: "folder")
        }
        Button {
            activeSheet = .folderEditor(.rename(folder: folder))
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button(role: .destructive) {
            confirmDeleteFolder(folder)
        } label: {
            Label("删除文件夹", systemImage: "trash")
        }
    }

    // MARK: - Bottom bars

    private var bottomArea: some View {
        VStack(spacing: 0) {
            if isSelecting {
                selectionActionBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            bottomTabBar
        }
        .background(
            AppTheme.background
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var bottomTabBar: some View {
        HStack(spacing: 4) {
            ForEach(VaultCategory.allCases) { category in
                let selected = category == currentCategory
                Button {
                    switchCategory(category)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: category.systemImage)
                            .font(.system(size: 13, weight: .semibold))
                        Text(category.title)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(selected ? AppTheme.accent : AppTheme.secondaryLabel)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(selected ? AppTheme.accent.opacity(0.12) : Color.clear)
                    .clipShape(Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(category.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var selectionActionBar: some View {
        HStack(spacing: 7) {
            Text(selectionSummary)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.leading, 4)
            Spacer(minLength: 2)
            selectionActionButton(
                title: "移动",
                systemImage: "folder",
                enabled: !selectedItemIDs.isEmpty
            ) {
                beginMoveSelectedItems()
            }
            selectionActionButton(
                title: "导出",
                systemImage: "lock.doc",
                enabled: hasSelection,
                emphasized: true
            ) {
                beginExportSelected()
            }
            selectionActionButton(
                title: "删除",
                systemImage: "trash",
                enabled: hasSelection,
                destructive: true
            ) {
                confirmDeleteSelection()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppTheme.separator.opacity(0.4), lineWidth: 0.5)
        )
    }

    private func selectionActionButton(
        title: String,
        systemImage: String,
        enabled: Bool,
        emphasized: Bool = false,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let foreground: Color
        if !enabled {
            foreground = AppTheme.tertiaryLabel
        } else if emphasized {
            foreground = .white
        } else if destructive {
            foreground = AppTheme.danger
        } else {
            foreground = AppTheme.label
        }
        let background: Color
        if emphasized, enabled {
            background = AppTheme.accent
        } else if destructive {
            background = AppTheme.danger.opacity(0.15)
        } else {
            background = AppTheme.elevated
        }

        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(foreground)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(background)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.55)
    }

    // MARK: - Selection state

    private var hasSelection: Bool {
        !selectedItemIDs.isEmpty || !selectedFolderIDs.isEmpty
    }

    private var selectionSummary: String {
        "已选 \(selectedItemIDs.count + selectedFolderIDs.count) 项"
    }

    private var allVisibleSelected: Bool {
        let visibleItemSet = Set(visibleItems.map { $0.id })
        let visibleFolderSet = Set(visibleFoldersForSelection.map { $0.id })
        guard !(visibleItemSet.isEmpty && visibleFolderSet.isEmpty) else { return false }
        return selectedItemIDs == visibleItemSet && selectedFolderIDs == visibleFolderSet
    }

    private func beginSelection() {
        isSelecting = true
        selectedItemIDs.removeAll()
        selectedFolderIDs.removeAll()
    }

    private func endSelection() {
        isSelecting = false
        selectedItemIDs.removeAll()
        selectedFolderIDs.removeAll()
    }

    private func selectAllVisible() {
        let visibleItemSet = Set(visibleItems.map { $0.id })
        let visibleFolderSet = Set(visibleFoldersForSelection.map { $0.id })
        if selectedItemIDs == visibleItemSet && selectedFolderIDs == visibleFolderSet {
            selectedItemIDs.removeAll()
            selectedFolderIDs.removeAll()
        } else {
            selectedItemIDs = visibleItemSet
            selectedFolderIDs = visibleFolderSet
        }
    }

    private func toggleItemSelection(_ item: VaultItem) {
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
        } else {
            selectedItemIDs.insert(item.id)
        }
    }

    private func toggleFolderSelection(_ folder: VaultFolder) {
        if selectedFolderIDs.contains(folder.id) {
            selectedFolderIDs.remove(folder.id)
        } else {
            selectedFolderIDs.insert(folder.id)
        }
    }

    // MARK: - Navigation & item actions

    private func switchCategory(_ category: VaultCategory) {
        if category == currentCategory {
            if openedFolderID != nil {
                openedFolderID = nil
                closeSearch()
                endSelection()
            }
            return
        }
        currentCategory = category
        openedFolderID = nil
        closeSearch()
        endSelection()
    }

    private func handleItemTap(_ item: VaultItem) {
        if isSelecting {
            toggleItemSelection(item)
        } else {
            openItem(item)
        }
    }

    private func openItem(_ item: VaultItem) {
        if item.mediaKind == .document {
            activeSheet = .quickLook(item)
        } else {
            var mediaItems = visibleItems.filter { $0.mediaKind != .document }
            if !mediaItems.contains(where: { $0.id == item.id }) {
                mediaItems.insert(item, at: 0)
            }
            photoModal = .viewer(item: item, items: mediaItems)
        }
    }

    private func handleFolderTap(_ folder: VaultFolder) {
        if isSelecting {
            toggleFolderSelection(folder)
        } else {
            openedFolderID = folder.id
            closeSearch()
        }
    }

    private func sortItems(_ items: [VaultItem]) -> [VaultItem] {
        switch sortOrder {
        case .newestFirst:
            return items.sorted { $0.createdAt > $1.createdAt }
        case .oldestFirst:
            return items.sorted { $0.createdAt < $1.createdAt }
        case .nameAscending:
            return items.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .nameDescending:
            return items.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedDescending }
        case .largestFirst:
            return items.sorted { $0.fileSize > $1.fileSize }
        }
    }

    private func sortFolders(_ folders: [VaultFolder]) -> [VaultFolder] {
        switch sortOrder {
        case .nameAscending:
            return folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .nameDescending:
            return folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .oldestFirst:
            return folders.sorted { $0.createdAt < $1.createdAt }
        case .newestFirst, .largestFirst:
            return folders.sorted { $0.createdAt > $1.createdAt }
        }
    }

    // MARK: - Gallery navigation swipes

    private var galleryNavigationAllowed: Bool {
        appModel.screen == .vault
            && !appModel.isStoppingCamera
            && !showFileImporter
            && activeSheet == nil
            && photoModal == nil
            && appModel.importProgress == nil
            && appModel.exportProgress == nil
            && appModel.shareRequest == nil
            && appModel.alert == nil
    }

    private func handleGallerySwipeRight() {
        guard galleryNavigationAllowed else { return }
        if openedFolderID != nil {
            // Inside a folder, the same right-edge swipe goes back to the gallery root.
            // Locking stays on the root screen and on the explicit lock button.
            openedFolderID = nil
            closeSearch()
            endSelection()
        } else {
            appModel.lockVaultNow()
        }
    }

    // MARK: - Imports

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            // The vault's own encrypted blob extensions are never valid import sources.
            let filtered = urls.filter { url in
                let ext = url.pathExtension.lowercased()
                return !["vlt", "vltthumb"].contains(ext) && !url.lastPathComponent.isEmpty
            }
            if filtered.isEmpty {
                // Let the document picker finish closing before the alert appears.
                appModel.presentAlertWhenActive(AppAlert(
                    title: "无法导入",
                    message: "没有可导入的文件。图库自身的加密数据文件（.vlt / .vltthumb）不能作为导入来源。"
                ))
            } else {
                appModel.startDocumentImport(urls: filtered)
            }
        case .failure(let error):
            let nsError = error as NSError
            if nsError.code == NSUserCancelledError { return }
            appModel.presentAlertWhenActive(AppAlert(
                title: "无法读取所选文件",
                message: error.localizedDescription
            ))
        }
    }

    // MARK: - Move / export / delete

    private func beginMoveSelectedItems() {
        let ids = Array(selectedItemIDs)
        guard !ids.isEmpty else { return }
        let items = repository.items.filter { ids.contains($0.id) }
        guard items.count == ids.count, let first = items.first else {
            appModel.alert = AppAlert(title: "无法移动", message: "部分所选文件已不存在，请重新选择。")
            return
        }
        guard items.allSatisfy({ $0.category == currentCategory }) else {
            appModel.alert = AppAlert(title: "无法移动", message: "选中的文件不属于当前分类，请重新选择。")
            return
        }
        activeSheet = .move(
            MoveItemRequest(
                itemIDs: ids,
                category: currentCategory,
                currentFolderID: items.count == 1 ? first.folderID : nil
            )
        )
    }

    private func beginExportSelected() {
        let plan = ExportPlanner.makePlan(
            category: currentCategory,
            items: repository.items,
            folders: repository.folders,
            selectedItemIDs: selectedItemIDs,
            selectedFolderIDs: selectedFolderIDs
        )
        guard !plan.isEmpty else {
            appModel.alert = AppAlert(title: "无法导出", message: "请先选择要导出的文件或文件夹。")
            return
        }
        activeSheet = .export(PendingExport(plan: plan))
    }

    private func exportSingleItem(_ item: VaultItem) {
        let plan = ExportPlanner.makePlan(
            category: item.category,
            items: repository.items,
            folders: repository.folders,
            selectedItemIDs: [item.id],
            selectedFolderIDs: []
        )
        guard !plan.isEmpty else {
            appModel.alert = AppAlert(title: "无法导出", message: "该项目已不存在，请重新选择。")
            return
        }
        activeSheet = .export(PendingExport(plan: plan))
    }

    private func confirmRevertEditedPhoto(_ item: VaultItem) {
        let model = appModel
        let repo = repository
        appModel.alert = AppAlert(
            title: "恢复原图",
            message: "将移除修改后的版本，恢复只显示原始照片。原始照片一直加密保存，不受影响。",
            primaryTitle: "恢复",
            primaryAction: {
                repo.revertEditedPhoto(itemID: item.id) { result in
                    if case .failure(let error) = result {
                        model.alert = AppAlert(
                            title: "恢复失败",
                            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        )
                    }
                }
            },
            secondaryTitle: "取消",
            isDestructive: true
        )
    }

    private func confirmDeleteSelection() {
        let itemIDs = selectedItemIDs
        let rawFolderIDs = selectedFolderIDs
        guard !itemIDs.isEmpty || !rawFolderIDs.isEmpty else { return }

        let affectedFolders = repository.folders.filter { rawFolderIDs.contains($0.id) && !$0.isDefault }
        let affectedFolderIDs = Set(affectedFolders.map { $0.id })
        let nestedCount = repository.items.filter { affectedFolderIDs.contains($0.folderID) }.count
        let singleCount = repository.items.filter { itemIDs.contains($0.id) && !affectedFolderIDs.contains($0.folderID) }.count

        var parts: [String] = []
        if !affectedFolders.isEmpty {
            parts.append("\(affectedFolders.count) 个文件夹（含其中 \(nestedCount) 个文件）")
        }
        if singleCount > 0 {
            parts.append("\(singleCount) 个文件")
        }
        let detail = parts.isEmpty ? "所选内容" : parts.joined(separator: "和")
        let retentionDays = VaultRepository.trashRetentionDays
        let message: String
        if !affectedFolders.isEmpty && singleCount > 0 {
            message = "将删除 \(detail)。文件夹中的文件和选中的文件都会移到“最近删除”，\(retentionDays) 天内可恢复；文件夹本身不会恢复。"
        } else if !affectedFolders.isEmpty {
            message = "将删除 \(detail)。其中的文件会移到“最近删除”，\(retentionDays) 天内可恢复；文件夹本身不会恢复。"
        } else {
            message = "将删除 \(detail)。文件会移到“最近删除”，\(retentionDays) 天内可恢复。"
        }

        let model = appModel
        let repo = repository
        appModel.alert = AppAlert(
            title: "确认删除",
            message: message,
            primaryTitle: "删除",
            primaryAction: { [weak model] in
                guard let model = model else { return }
                endSelection()
                if let id = openedFolderID, affectedFolderIDs.contains(id) {
                    openedFolderID = nil
                }
                repo.deleteSelection(itemIDs: itemIDs, folderIDs: affectedFolderIDs) { result in
                    if case .failure(let error) = result {
                        model.alert = AppAlert(
                            title: "删除失败",
                            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        )
                    }
                }
            },
            secondaryTitle: "取消",
            isDestructive: true
        )
    }

    private func confirmDeleteFolder(_ folder: VaultFolder) {
        guard !folder.isDefault else { return }
        let count = repository.itemCount(inFolder: folder.id)
        let message = count > 0
            ? "将删除文件夹「\(folder.name)」。其中的 \(count) 个文件会移到“最近删除”，\(VaultRepository.trashRetentionDays) 天内可恢复；文件夹本身不会恢复。"
            : "将删除空文件夹「\(folder.name)」。"
        let model = appModel
        let repo = repository
        appModel.alert = AppAlert(
            title: "删除文件夹",
            message: message,
            primaryTitle: "删除",
            primaryAction: {
                repo.deleteFolder(id: folder.id) { result in
                    switch result {
                    case .success:
                        if openedFolderID == folder.id {
                            openedFolderID = nil
                            closeSearch()
                            endSelection()
                        }
                    case .failure(let error):
                        model.alert = AppAlert(
                            title: "删除失败",
                            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        )
                    }
                }
            },
            secondaryTitle: "取消",
            isDestructive: true
        )
    }

    private func confirmDeleteItems(_ ids: Set<UUID>) {
        let count = repository.items.filter { ids.contains($0.id) }.count
        guard count > 0 else { return }
        let model = appModel
        let repo = repository
        appModel.alert = AppAlert(
            title: "删除文件",
            message: "将把 \(count) 个文件移到“最近删除”，\(VaultRepository.trashRetentionDays) 天内可恢复。",
            primaryTitle: "删除",
            primaryAction: {
                repo.moveItemsToTrash(ids: ids) { result in
                    if case .failure(let error) = result {
                        model.alert = AppAlert(
                            title: "删除失败",
                            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        )
                    }
                }
                selectedItemIDs.subtract(ids)
            },
            secondaryTitle: "取消",
            isDestructive: true
        )
    }

    // MARK: - Sheets

    /// Starts a confirmed export only after the export sheet has fully dismissed, then
    /// lets the root view present the system share sheet without a presentation race.
    private func handleActiveSheetDismissed() {
        guard let start = pendingExportStart else { return }
        pendingExportStart = nil
        DispatchQueue.main.async {
            appModel.startExport(
                plan: start.plan,
                format: start.format,
                password: start.password,
                stripMetadata: start.stripMetadata
            )
        }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: VaultSheet) -> some View {
        switch sheet {
        case .settings:
            SettingsView()
                .environmentObject(appModel)
                .environmentObject(appModel.settings)
                .environmentObject(repository)
        case .trash:
            RecentlyDeletedView()
                .environmentObject(repository)
        case .photoPicker:
            PhotoPickerView { results in
                appModel.startPhotoImport(results: results)
            }
            .ignoresSafeArea()
        case .folderEditor(let mode):
            FolderEditorView(mode: mode, repository: repository)
        case .move(let request):
            MoveItemSheet(request: request, repository: repository) {
                endSelection()
            }
        case .export(let pending):
            ExportSheetView(pending: pending, onConfirm: { format, password, stripMetadata in
                endSelection()
                pendingExportStart = ExportStartRequest(
                    plan: pending.plan,
                    format: format,
                    password: password,
                    stripMetadata: stripMetadata
                )
            })
            .environmentObject(appModel)
        case .itemRenamer(let item):
            ItemRenameView(item: item, repository: repository)
        case .quickLook(let item):
            QuickLookSheet(item: item)
                .environmentObject(appModel)
        }
    }
}

// MARK: - Sheet routing

private enum VaultSheet: Identifiable {
    case settings
    case trash
    case photoPicker
    case folderEditor(FolderEditorView.Mode)
    case move(MoveItemRequest)
    case export(PendingExport)
    case quickLook(VaultItem)
    case itemRenamer(VaultItem)

    var id: String {
        switch self {
        case .settings:
            return "settings"
        case .trash:
            return "trash"
        case .photoPicker:
            return "photoPicker"
        case .folderEditor(let mode):
            return "folderEditor-\(mode.id)"
        case .move(let request):
            return "move-\(request.id.uuidString)"
        case .export(let pending):
            return "export-\(pending.id.uuidString)"
        case .quickLook(let item):
            return "quickLook-\(item.id.uuidString)"
        case .itemRenamer(let item):
            return "renameItem-\(item.id.uuidString)"
        }
    }
}

/// Full-screen photo presentation: viewing or non-destructive editing.
private enum PhotoModal: Identifiable {
    case viewer(item: VaultItem, items: [VaultItem])
    case editor(VaultItem)

    var id: String {
        switch self {
        case .viewer(let item, _):
            return "viewer-\(item.id.uuidString)"
        case .editor(let item):
            return "editor-\(item.id.uuidString)"
        }
    }
}

/// Frame of the gallery utility icon row in the window's global coordinate space,
/// matching the UIKit window coordinates reported by `GallerySwipeGestureView`.
private struct QuickActionsFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

/// Observes a rightward horizontal swipe across the gallery with a window-level UIKit pan
/// recognizer to lock the vault and return to the calculator. A SwiftUI `DragGesture`
/// attached to the gallery's `ScrollView` via `.simultaneousGesture` stops firing reliably
/// on iOS 26, where simultaneous gestures are no longer recognized alongside ancestor
/// scroll gestures. The recognizer never cancels touches, so scrolling, buttons and the
/// utility icon row keep working.
private struct GallerySwipeGestureView: UIViewRepresentable {
    let isEnabled: Bool
    let shouldIgnoreStart: (CGPoint) -> Bool
    let onSwipeRight: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.onWindowChanged = { [weak view] in
            coordinator.attach(to: view?.window)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(to: uiView.window)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onWindowChanged: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChanged?()
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: GallerySwipeGestureView
        private weak var window: UIWindow?
        private var panRecognizer: UIPanGestureRecognizer?

        init(_ parent: GallerySwipeGestureView) {
            self.parent = parent
        }

        func attach(to window: UIWindow?) {
            guard let window = window else {
                detach()
                return
            }
            if self.window === window, panRecognizer != nil { return }
            detach()
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.minimumNumberOfTouches = 1
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.window = window
            panRecognizer = recognizer
        }

        func detach() {
            if let panRecognizer = panRecognizer {
                panRecognizer.delegate = nil
                panRecognizer.view?.removeGestureRecognizer(panRecognizer)
            }
            panRecognizer = nil
            window = nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard recognizer.state == .ended, parent.isEnabled, let window = window else { return }
            let translation = recognizer.translation(in: window)
            let dx = translation.x
            let dy = translation.y
            guard abs(dx) >= 80, abs(dx) > abs(dy) * 1.6 else { return }
            let location = recognizer.location(in: window)
            let start = CGPoint(x: location.x - dx, y: location.y - dy)
            guard !parent.shouldIgnoreStart(start) else { return }
            guard dx > 0 else { return }
            parent.onSwipeRight()
        }
    }
}
