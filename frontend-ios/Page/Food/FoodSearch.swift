import CalCoCore
import SwiftUI
import UIKit

struct FoodSearch: View {
    let view: SearchView
    let page: PageContext
    let send: @MainActor (SearchEvent) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var showsInlineScopes = false
    @State private var inlineSearchIsFocused = false
    @State private var scannerSearchIsFocused = false

    private var scopeBinding: Binding<SearchScope> {
        Binding(get: { view.scope }, set: { send(.scope($0)) })
    }

    private var searchText: Binding<String> {
        Binding(
            get: { view.query },
            set: { newText in
                guard newText != view.query else { return }
                send(.query(newText))
            },
        )
    }

    private var prompt: String {
        switch view.scope {
        case .myFoods: String(localized: "search.prompt.myFoods")
        case .myMeals: String(localized: "search.prompt.myMeals")
        case .all, .history, .barcode: String(localized: "search.prompt")
        }
    }

    /// The system search field would take over the top bar on iPad, hiding the
    /// tab menu while focused, and its scope bar pushes the results down when
    /// it appears. The inline field stays put.
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if view.scope != .myMeals, !view.completions.isEmpty {
                    completions
                }
                content
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("search.screen")
        .overlay(alignment: .top) {
            if view.searching, case .results(.ready, _, _, _, _, _) = view.body {
                ProgressView()
                    .controlSize(.small)
                    .padding(Spacing.s)
                    .background(.regularMaterial, in: Circle())
                    .padding(.top, Spacing.s)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("search.loading.inline")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            inlineSearch
        }
        .navigationTitle(String(localized: "search.title"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "search.back")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    dismissSearchKeyboard()
                    send(.createAdHoc)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(String(localized: "search.add"))
                .accessibilityIdentifier("search.add")
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, view.overlay?.isScanning == true {
                send(.cancelScan)
            }
        }
        .sheet(isPresented: Binding(
            get: { view.overlay != nil },
            set: {
                if !$0, view.overlay != nil {
                    send(.closeScanner)
                }
            },
        )) {
            if let panel = view.overlay {
                scannerSheet(panel)
            }
        }
    }

    /// Toolbar search can outlive the popped Add Food page on iPhone and iPad,
    /// leaving its scope bar, field and keyboard over Diary. Keep it inside this page.
    private var inlineSearch: some View {
        VStack(spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                InlineSearchBar(
                    text: searchText,
                    isFocused: $inlineSearchIsFocused,
                    placeholder: prompt,
                    keyboardType: .default,
                    lookupAccessory: false,
                    canLookup: true,
                    onBeginEditing: { showsInlineScopes = true },
                    onSubmit: { send(.submit) },
                    onLookup: {},
                )
                .padding(.horizontal, -InlineSearchBar.sideMargin)
                Button {
                    dismissSearchKeyboard()
                    send(.openScanner)
                } label: {
                    Image(systemName: "barcode.viewfinder")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "search.scanBarcode"))
                .accessibilityIdentifier("search.scanBarcode")
            }
            if showsInlineScopes {
                Picker(selection: scopeBinding) {
                    ForEach(view.scopes.filter { $0.scope != .barcode }, id: \.scope) { option in
                        Text(option.label).tag(option.scope)
                    }
                } label: {
                    Text(prompt)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("scopeBar")
            }
        }
        .padding(.horizontal)
        .padding(.bottom, Spacing.s)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func scannerSheet(_ panel: ScannerView) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    InlineSearchBar(
                        text: Binding(get: { panel.code }, set: { send(.barcode($0)) }),
                        isFocused: $scannerSearchIsFocused,
                        placeholder: String(localized: "barcode.field"),
                        fieldIdentifier: "search.barcode.field",
                        keyboardType: .asciiCapableNumberPad,
                        lookupAccessory: true,
                        canLookup: canLookUp(panel),
                        onBeginEditing: {},
                        onSubmit: submitBarcodeLookup,
                        onLookup: submitBarcodeLookup,
                    )
                    .padding(.horizontal, -InlineSearchBar.sideMargin)
                    barcodeContent(panel)
                }
                .padding(.horizontal)
            }
            .background(FamilyPalette.paper)
            .navigationTitle(String(localized: "search.scanner.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "diary.common.cancel")) {
                        send(.closeScanner)
                    }
                    .accessibilityIdentifier("search.scanner.cancel")
                }
            }
        }
    }

    private func dismissSearchKeyboard() {
        inlineSearchIsFocused = false
        scannerSearchIsFocused = false
        // The inline field resigns asynchronously, which loses the race with a
        // sheet appearing and brings the keyboard back when the sheet closes.
        UIApplication.shared.hideKeyboard()
    }

    private func canLookUp(_ panel: ScannerView) -> Bool {
        !panel.code.isEmpty && !panel.lookingUp && !panel.isScanning
    }

    private func submitBarcodeLookup() {
        dismissSearchKeyboard()
        send(.lookUpBarcode)
    }

    private var completions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                ForEach(view.completions, id: \.text) { completion in
                    Button {
                        send(.complete(completion.text))
                    } label: {
                        Text(completion.label)
                            .numeral(.caption)
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("search.category.\(completion.text)")
                }
            }
            .padding(.horizontal)
        }
        .padding(.top, Spacing.s)
        .accessibilityIdentifier("search.categories")
    }

    @ViewBuilder
    private var content: some View {
        switch view.body {
        case let .recents(status, rows, _):
            recents(status, rows)
        case let .results(status, rows, _, hasMore, loadingMore, moreError):
            switch status {
            case .loading:
                resultsPlaceholder
            case let .failed(problem):
                LoadFailure(problem: problem, retryIdentifier: "search.retry")
                    .padding()
                    .accessibilityIdentifier("search.error")
            case .ready where rows.isEmpty:
                emptyResults
            case .ready:
                results(rows, hasMore: hasMore, loadingMore: loadingMore, moreError: moreError)
            }
        case .barcode:
            EmptyView()
        }
    }

    /// Without a query, an empty My Foods or My Meals means "nothing saved yet".
    @ViewBuilder
    private var emptyResults: some View {
        let isBrowsing = view.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch view.scope {
        case .myFoods where isBrowsing:
            emptyState(
                title: String(localized: "search.myFoods.empty"),
                systemImage: "fork.knife",
                identifier: "search.myFoods.empty",
            )
        case .myMeals where isBrowsing:
            emptyState(
                title: String(localized: "search.myMeals.empty"),
                systemImage: "square.stack.3d.up",
                identifier: "search.myMeals.empty",
            )
        default:
            emptyView
        }
    }

    /// Empty states sit on a card so the mascot has breathing room. The
    /// minimum height centres short states, while the flexible frame lets
    /// Dynamic Type grow the card instead of clipping it.
    private func emptyCard(@ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.l)
            .frame(minHeight: 240, alignment: .center)
            .background(
                RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous)
                    .fill(FamilyPalette.card),
            )
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
    }

    private func emptyState(title: String, systemImage: String, identifier: String) -> some View {
        emptyCard {
            ContentState(kind: .empty(
                title: title,
                message: nil,
                systemImage: systemImage,
                action: nil,
                mascot: .empty,
            ))
            .accessibilityIdentifier(identifier)
        }
    }

    private func results(
        _ rows: [ResultView], hasMore: Bool, loadingMore: Bool, moreError: String?,
    ) -> some View {
        LazyVStack(spacing: 0) {
            LazyVStack(spacing: 0) {
                ForEach(rows, id: \.self) { result in
                    SearchResultRow(result: result, showsKindPill: view.scope != .myMeals) {
                        dismissSearchKeyboard()
                        send(result.isMeal ? .openMeal(result.id) : .openProduct(result.id))
                    }
                    .onAppear {
                        if hasMore, moreError == nil, result == rows.last {
                            send(.loadMore)
                        }
                    }
                    if result != rows.last {
                        Divider().padding(.leading)
                    }
                }
            }
            .searchCard()
            if loadingMore {
                ProgressView()
                    .controlSize(.small)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("search.loadMore.loading")
            } else if moreError != nil {
                Button {
                    send(.loadMore)
                } label: {
                    Text(String(localized: "search.loadMore.retry"))
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .padding()
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("search.loadMore.retry")
            }
        }
        .accessibilityIdentifier("search.results")
    }

    /// First-query loading keeps the results region in place with three
    /// representative rows. It deliberately carries neither `search.results`
    /// nor any `search.result.<id>` identifier.
    private var resultsPlaceholder: some View {
        LazyVStack(spacing: 0) {
            ForEach(0 ..< 3, id: \.self) { index in
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("Placeholder")
                        .font(.body)
                    Text("Placeholder")
                        .font(.subheadline)
                    Text("Placeholder")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, Spacing.s)
                .redacted(reason: .placeholder)
                if index < 2 {
                    Divider().padding(.leading)
                }
            }
        }
        .searchCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "search.loading"))
        .accessibilityIdentifier("search.loading")
    }

    @ViewBuilder
    private func recents(_ status: Status, _ rows: [RecentView]) -> some View {
        switch status {
        case .loading:
            recentsPlaceholder
        case let .failed(problem):
            LoadFailure(problem: problem, retryIdentifier: "search.recents.retry")
                .padding()
        case .ready where rows.isEmpty:
            idleView
        case .ready:
            LazyVStack(spacing: 0) {
                recentsHeader
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.key) { item in
                        recentRow(item)
                        if item.key != rows.last?.key {
                            Divider().padding(.leading)
                        }
                    }
                }
                .searchCard()
            }
            .accessibilityIdentifier("search.recents")
        }
    }

    private var recentsHeader: some View {
        Text(String(localized: "search.recents.title"))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, Spacing.m)
    }

    /// A recents refresh with no prior rows keeps the real section header
    /// and three representative rows instead of a full-region spinner.
    private var recentsPlaceholder: some View {
        VStack(spacing: 0) {
            recentsHeader
            VStack(spacing: 0) {
                ForEach(0 ..< 3, id: \.self) { index in
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text("Placeholder")
                            .font(.body)
                        Text("Placeholder")
                            .font(.subheadline)
                        Text("Placeholder")
                            .font(.subheadline)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, Spacing.s)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .redacted(reason: .placeholder)
                    if index < 2 {
                        Divider().padding(.leading)
                    }
                }
            }
            .searchCard()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "search.loading"))
        .accessibilityIdentifier("search.recents.loading")
    }

    private func recentRow(_ item: RecentView) -> some View {
        Button {
            dismissSearchKeyboard()
            if let meal = item.mealId {
                send(.openMeal(meal))
            } else if let product = item.productId {
                send(.openProduct(product))
            }
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Text(item.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if item.mealId != nil {
                        LogItemKindPill()
                    }
                }
                if let brand = item.brand {
                    Text(brand)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(item.quantity)
                    .numeral(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("search.recent.\(item.key)")
    }

    private func barcodeContent(_ panel: ScannerView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            barcodeControls(panel)
            BarcodeCameraSection(scanner: panel.scanner)
            barcodeResult(panel)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical)
    }

    private func barcodeControls(_ panel: ScannerView) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.m) { scanControl(panel); lookupControl(panel) }
            VStack(spacing: Spacing.s) { scanControl(panel); lookupControl(panel) }
        }
    }

    private func scanControl(_ panel: ScannerView) -> some View {
        actionButton(
            panel.isScanning
                ? String(localized: "barcode.cancel")
                : String(localized: "barcode.scan"),
            systemImage: panel.isScanning ? "xmark" : "barcode.viewfinder",
            identifier: panel.isScanning
                ? "search.barcode.cancelButton" : "search.barcode.scanButton",
        ) {
            dismissSearchKeyboard()
            send(panel.isScanning ? .cancelScan : .scan)
        }
        .buttonStyle(.bordered)
    }

    private func lookupControl(_ panel: ScannerView) -> some View {
        actionButton(
            String(localized: "search.barcode.lookup"),
            systemImage: "magnifyingglass",
            identifier: "search.barcode.lookupButton",
        ) {
            submitBarcodeLookup()
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canLookUp(panel))
    }

    @ViewBuilder
    private func barcodeResult(_ panel: ScannerView) -> some View {
        if panel.lookingUp {
            loadingView(identifier: "search.barcode.loading")
        } else if panel.notFound {
            Text("barcode.notFound.title")
                .font(.headline)
                .accessibilityIdentifier("search.barcode.notFound")
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text("barcode.notFound.adHoc.title").font(.subheadline.weight(.semibold))
                Text("barcode.notFound.adHoc.description").foregroundStyle(.secondary)
                actionButton(
                    String(localized: "barcode.notFound.enterManually"),
                    systemImage: "square.and.pencil",
                    identifier: "search.barcode.enterManually",
                ) {
                    dismissSearchKeyboard()
                    send(.createAdHoc)
                }
                .buttonStyle(.bordered)
            }
        } else if let problem = panel.problem {
            LoadFailure(problem: problem, retryIdentifier: "search.barcode.retry") { submitBarcodeLookup() }
                .accessibilityIdentifier("search.error")
        } else if !panel.isScanning {
            ContentState(kind: .empty(
                title: String(localized: "search.barcode.title"),
                message: String(localized: "search.barcode.prompt"),
                systemImage: "barcode",
                action: nil,
            ))
            .accessibilityIdentifier("search.barcode.idle")
        }
    }

    private func actionButton(
        _ title: String,
        systemImage: String,
        identifier: String,
        action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(identifier)
    }

    private var idleView: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(String(localized: "search.empty.prompt"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .accessibilityIdentifier("search.idle")
    }

    private func loadingView(identifier: String) -> some View {
        ContentState(kind: .loading(message: String(localized: "search.loading")))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier(identifier)
    }

    private var emptyView: some View {
        emptyCard {
            ContentState(kind: .empty(
                title: String(localized: "search.empty.noResults"),
                message: nil,
                systemImage: "magnifyingglass",
                action: nil,
                mascot: .empty,
            ))
            .accessibilityIdentifier("search.empty")
        }
    }
}

private extension ScannerView {
    var isScanning: Bool {
        scanner == .starting || scanner == .scanning
    }
}

private extension Completion {
    var label: String {
        guard let count else { return text }
        return String(format: String(localized: "search.category.suggestion"), text, Int64(count))
    }
}

private struct InlineSearchBar: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let placeholder: String
    var fieldIdentifier: String = "search.inline.field"
    let keyboardType: UIKeyboardType
    let lookupAccessory: Bool
    let canLookup: Bool
    let onBeginEditing: () -> Void
    let onSubmit: () -> Void
    let onLookup: () -> Void

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.searchTextField.accessibilityIdentifier = fieldIdentifier
        bar.searchTextField.returnKeyType = .search
        bar.delegate = context.coordinator
        return bar
    }

    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.parent = self
        if bar.text != text {
            bar.text = text
        }
        bar.placeholder = placeholder
        if bar.searchTextField.keyboardType != keyboardType {
            bar.searchTextField.keyboardType = keyboardType
            bar.searchTextField.reloadInputViews()
        }
        if lookupAccessory != context.coordinator.hasLookupAccessory {
            context.coordinator.hasLookupAccessory = lookupAccessory
            if lookupAccessory {
                bar.searchTextField.inputAccessoryView = context.coordinator.makeLookupAccessory()
            } else {
                bar.searchTextField.inputAccessoryView = nil
                context.coordinator.lookupItem = nil
            }
            if bar.searchTextField.isFirstResponder {
                bar.searchTextField.reloadInputViews()
            }
        }
        context.coordinator.lookupItem?.isEnabled = canLookup
        if !isFocused, bar.searchTextField.isFirstResponder {
            // Resigning here synchronously re-enters SwiftUI's responder graph
            // while it is updating, causing an AttributeGraph cycle.
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak bar] in
                guard !coordinator.parent.isFocused else { return }
                bar?.searchTextField.resignFirstResponder()
            }
        }
    }

    /// UIKit's own space beside the field inside the bar. Callers cancel it, so
    /// the field lines up with the cards below.
    static let sideMargin: CGFloat = Spacing.s

    /// UIKit's own space above and below the field inside the bar.
    private static let barMargins: CGFloat = 20

    /// The field grows with Dynamic Type and spills over the title above and
    /// the scopes below any shorter frame. The page supplies its own spacing,
    /// so only the field's height is claimed: 44 pt at the default size.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView bar: UISearchBar, context _: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let fitting = bar.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(44, fitting - Self.barMargins))
    }

    static func dismantleUIView(_ bar: UISearchBar, coordinator _: Coordinator) {
        bar.delegate = nil
        bar.searchTextField.resignFirstResponder()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: InlineSearchBar
        var hasLookupAccessory = false
        var lookupItem: UIBarButtonItem?

        init(_ parent: InlineSearchBar) {
            self.parent = parent
        }

        func makeLookupAccessory() -> UIToolbar {
            let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
            toolbar.autoresizingMask = .flexibleWidth
            let item = UIBarButtonItem(
                title: String(localized: "search.barcode.lookup"),
                style: .prominent,
                target: self,
                action: #selector(lookupTapped),
            )
            item.accessibilityIdentifier = "search.barcode.keyboardLookup"
            toolbar.items = [UIBarButtonItem(systemItem: .flexibleSpace), item]
            lookupItem = item
            return toolbar
        }

        @objc func lookupTapped() {
            parent.onLookup()
        }

        func searchBarTextDidBeginEditing(_: UISearchBar) {
            parent.isFocused = true
            parent.onBeginEditing()
        }

        func searchBarTextDidEndEditing(_: UISearchBar) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }

        func searchBar(_: UISearchBar, textDidChange searchText: String) {
            parent.text = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.searchTextField.resignFirstResponder()
            parent.onSubmit()
        }
    }
}

private extension View {
    func searchCard() -> some View {
        background(FamilyPalette.card)
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
            .padding(.horizontal)
            .padding(.top, Spacing.s)
    }
}
