import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import SwiftUI

struct NetworksListView: View {
    
    private enum CustomLoadState: Equatable {
        case loading, failed, loaded([EthereumNetwork])
    }

    private let mainnets = Networks.mainnets
    private let testnets = Networks.testnets
    private let pinned = Networks.pinned
    @State private var custom = CustomLoadState.loading
    
#if !os(macOS)
    @Environment(\.presentationMode) private var presentationMode
#endif
    @State private var selectedNetwork: EthereumNetwork?

    private var offeredSelection: EthereumNetwork? {
        guard let selectedNetwork else { return nil }
        if let bundled = Networks.allBundled.first(where: { $0.hasSameRoute(as: selectedNetwork) }) {
            return bundled
        }
        guard case .loaded(let networks) = custom else { return nil }
        return networks.first { $0.hasSameRoute(as: selectedNetwork) }
    }
    
    private let completion: ((EthereumNetwork?) -> Void)
    
    var body: some View {
#if os(macOS)
        VStack {
            list()
            HStack {
                Button(Strings.cancel) { completion(nil) }.keyboardShortcut(.cancelAction)
                Button(Strings.ok) { completion(offeredSelection) }.keyboardShortcut(.defaultAction)
                    .disabled(offeredSelection == nil)
            }.frame(height: 36).offset(CGSize(width: 0, height: -6))
        }
#else
        NavigationView {
            list(showsAdaptiveTitle: true)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(leading: Button(action: {
                completion(offeredSelection)
                presentationMode.wrappedValue.dismiss() }) {
                    Text(Strings.done).bold()
                }.disabled(offeredSelection == nil))
        }
#endif
    }
    
    init(selectedNetwork: EthereumNetwork?, completion: @escaping ((EthereumNetwork?) -> Void)) {
        self._selectedNetwork = State(initialValue: selectedNetwork)
        self.completion = completion
    }
    
    @ViewBuilder
    private func list(showsAdaptiveTitle: Bool = false) -> some View {
        List {
#if !os(macOS)
            if showsAdaptiveTitle {
                Text(Strings.selectNetwork)
                    .font(.largeTitle.bold())
                    .minimumScaleFactor(0.72)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 10, trailing: 20))
                    .listRowBackground(Color(uiColor: .systemBackground))
                    .listRowSeparator(.hidden)
                    .accessibilityAddTraits(.isHeader)
            }
#endif
            networkSection(networks: pinned, title: Strings.pinned)
            networkSection(networks: mainnets, title: Strings.mainnets)
            switch custom {
            case .loading:
                ProgressView(Strings.loading)
            case .failed:
                Section(header: Text(Strings.customNetworks)) {
                    Text(Strings.failedToLoad)
                    Button(Strings.tryAgain) { custom = .loading }
                }
            case .loaded(let networks):
                if !networks.isEmpty {
                    networkSection(networks: networks, title: Strings.customNetworks)
                }
            }
            networkSection(networks: testnets, title: Strings.testnets)
        }
        .task(id: custom) {
            guard case .loading = custom else { return }
            let networks = await ApplicationServices.shared.networks.loadCustomNetworksForSelection()
            guard !Task.isCancelled else { return }
            custom = networks.map(CustomLoadState.loaded) ?? .failed
        }
#if !os(macOS)
        .contentMargins(.top, 0, for: .scrollContent)
#endif
    }
    
    @ViewBuilder
    private func networkSection(networks: [EthereumNetwork], title: String? = nil) -> some View {
        Section(header: title.map { Text($0) }) {
            ForEach(networks, id: \.self) { network in
                let selected = selectedNetwork?.hasSameRoute(as: network) == true
                Button {
                    selectedNetwork = selected ? nil : network
                } label: {
                    HStack {
                        Text(verbatim: ApprovalTextSanitizer.networkLabel(network))
                        Spacer()
                        if selected {
                            Image.checkmark
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
    
}
