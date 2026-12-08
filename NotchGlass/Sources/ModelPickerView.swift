import SwiftUI
import AppKit
import QuartzCore

/// One model in the picker's menu: the model itself plus which provider serves it and
/// whether that provider has a usable key. Keyless models still appear (so the user
/// sees what a key would unlock); picking one runs the "Add key" route into that
/// provider's setup instead of switching the backend.
struct PickerModel: Identifiable {
    let provider: Provider
    let providerName: String
    let hasKey: Bool
    /// Whether this model is in its provider's shortlist. For
    /// OpenRouter that's the auto-router plus the most-used few of its free lineup;
    /// for other providers, the curated picks topped up with the newest models the
    /// vendor serves; for keyless providers, one representative row. Built by
    /// `ModelCatalogStore.shortlistIDs`.
    let featured: Bool
    let info: ModelInfo
    /// The title the menu item carries. Usually the catalog's own
    /// name, but Claude Code rows are CLI **aliases** ("opus") and a bare family
    /// word names a shelf, not a model — once the CLI probe lands they read as the
    /// concrete model the alias runs today ("Claude Opus 4.8"). Stored rather than
    /// computed so the rows genuinely rebuild when that probe publishes.
    let displayName: String
    /// (provider, id) is unique across the catalog — the same id can appear under
    /// two aggregators, so the pair, not the id alone, identifies a row.
    var id: String { "\(provider.rawValue):\(info.id)" }
}

// MARK: - The picker

/// The model chooser is the **system's own menu** — no card, no search field, no
/// custom list, and no long cross-provider run of rows in an order nobody could
/// name. The top level is the providers you can call, each one opening its own
/// models. Families keep their
/// catalog order while siblings rank by cost efficiency, so comparisons stay local
/// instead of turning the whole menu into one cross-vendor leaderboard.
///
/// Providers with no key live under their own section header; picking one of their
/// models runs the "Add key" route rather than switching the backend.
///
/// The menu is a snapshot taken when it opens: a live-model refresh that lands while
/// it's up shows on the next open, which is how every other menu on the system
/// behaves.
/// An optional leading item in `modelMenu` that resets to following the app's
/// default (main) model instead of pinning a specific provider/model pair.
struct ModelMenuDefaultOption {
    let title: String
    let subtitle: String?
    let isSelected: Bool
    let onSelect: () -> Void
}

extension View {
    /// Pop the model menu from this view's bottom edge when `isPresented` turns true.
    ///
    /// - Parameters:
    ///   - lockedProvider: when set, the provider was already chosen one row up, so
    ///     the menu is that provider's models flat — no provider level at all.
    ///   - centered: hang the menu centred under the anchor (the panel body) rather
    ///     than from its left edge (a chip).
    ///   - defaultOption: optional leading item (e.g. "Default model") that clears
    ///     any explicit pin and follows the main model.
    func modelMenu(isPresented: Binding<Bool>,
                   models: [PickerModel],
                   selectedProvider: Provider?,
                   selectedID: String?,
                   lockedProvider: Provider? = nil,
                   centered: Bool = false,
                   defaultOption: ModelMenuDefaultOption? = nil,
                   onSelect: @escaping (Provider, String) -> Void,
                   onConfigure: @escaping (PickerModel) -> Void) -> some View {
        background(
            ModelMenuPresenter(isPresented: isPresented, models: models,
                               selectedProvider: selectedProvider, selectedID: selectedID,
                               lockedProvider: lockedProvider, centered: centered,
                               defaultOption: defaultOption,
                               onSelect: onSelect, onConfigure: onConfigure)
        )
    }
}

/// The AppKit half: an empty view that matches the anchor's frame (it's a
/// `.background`) and pops the menu from it. A menu needs a real `NSView` to
/// position against, which is the only reason this exists.
private struct ModelMenuPresenter: NSViewRepresentable {
    @Binding var isPresented: Bool
    let models: [PickerModel]
    let selectedProvider: Provider?
    let selectedID: String?
    let lockedProvider: Provider?
    let centered: Bool
    let defaultOption: ModelMenuDefaultOption?
    let onSelect: (Provider, String) -> Void
    let onConfigure: (PickerModel) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        // Decoration only — the SwiftUI content in front of it takes every click.
        v.setAccessibilityElement(false)
        return v
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.parent = self
        guard isPresented, !context.coordinator.showing else { return }
        context.coordinator.showing = true
        // Never from inside a view update: `popUp` runs its own event loop.
        DispatchQueue.main.async { context.coordinator.present(from: view) }
    }

    final class Coordinator: NSObject, NSMenuDelegate {
        var parent: ModelMenuPresenter
        /// True from the moment a present is scheduled until the menu closes — a
        /// re-render while the menu is up must not stack a second one.
        var showing = false
        /// The visible height of the display the menu opens on, read at present
        /// time. A list taller than this is nested (see `addRows`).
        private var screenHeight: CGFloat = 800

        init(_ parent: ModelMenuPresenter) { self.parent = parent }

        // MARK: Presenting

        func present(from view: NSView) {
            // ⌘⇧I can arm the menu while the island is still springing open, and a
            // menu pins to the anchor's frame at present time only — so wait for the
            // anchor to hold still first (`SettledPopover` does the same for the
            // popovers, for the same reason).
            afterSettle(view, frame: view.window?.frame ?? .zero,
                        deadline: Date().addingTimeInterval(1.2)) { [weak view] in
                guard let view, view.window != nil else {
                    self.finish()
                    return
                }
                self.screenHeight = (view.window?.screen ?? NSScreen.main)?
                    .visibleFrame.height ?? 800
                let menu = self.buildMenu()
                let isDark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                MainActor.assumeIsolated {
                    LiquidGlassNSMenuPanel.show(
                        menu: menu,
                        anchoredTo: view,
                        centered: self.parent.centered,
                        isDark: isDark
                    ) {
                        self.finish()
                    }
                }
            }
        }

        private func finish() {
            showing = false
            if parent.isPresented { parent.isPresented = false }
        }

        /// Run `action` once the anchor's window has held still for a beat, checking
        /// on short hops (a spring's tail emits no "done" signal), giving up at
        /// `deadline` and running anyway.
        private func afterSettle(_ view: NSView, frame: NSRect, deadline: Date,
                                 _ action: @escaping () -> Void) {
            let now = view.window?.frame ?? .zero
            if now == frame || Date() >= deadline {
                action()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak view] in
                    guard let view else { return action() }
                    self.afterSettle(view, frame: now, deadline: deadline, action)
                }
            }
        }

        // MARK: Building

        /// Every menu and submenu comes from here so each one reaches the delegate.
        /// `willHighlightItem` is per-menu, and a model row lives in a submenu two
        /// levels down — a delegate on the root alone would hear nothing.
        private func newMenu() -> NSMenu {
            let menu = NSMenu()
            menu.delegate = self
            return menu
        }

        private func buildMenu() -> NSMenu {
            let menu = newMenu()
            let models = parent.models
            if let def = parent.defaultOption {
                let item = NSMenuItem(title: def.title, action: #selector(pickDefault(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.state = def.isSelected ? .on : .off
                if let subtitle = def.subtitle, !subtitle.isEmpty {
                    if #available(macOS 14.4, *) {
                        item.subtitle = subtitle
                    } else {
                        item.title = "\(def.title)  ·  \(subtitle)"
                    }
                }
                menu.addItem(item)
                if !models.isEmpty {
                    menu.addItem(.separator())
                }
            }
            // Locked to one provider: its models, flat. A single-item provider level
            // would be a step that leads nowhere.
            if let locked = parent.lockedProvider {
                fill(menu, with: models.filter { $0.provider == locked })
                return menu
            }
            var order: [Provider] = []
            var byProvider: [Provider: [PickerModel]] = [:]
            for m in models {
                if byProvider[m.provider] == nil { order.append(m.provider) }
                byProvider[m.provider, default: []].append(m)
            }
            // Two blocks, not one list. Notchi ships with the app and spends the
            // balance in the card above; every other row is an account you hold
            // with someone else. So it leads the menu, above the separator, under
            // its own heading — but as one submenu like any other provider: its
            // lineup on the top level would push every other backend off the
            // bottom of the menu.
            let house = order.filter(\.isFirstParty)
            let houseModels = house.flatMap { byProvider[$0] ?? [] }
            if !houseModels.isEmpty {
                menu.addItem(.sectionHeader(title: L("model.picker.official")))
                for p in house where !(byProvider[p] ?? []).isEmpty {
                    menu.addItem(providerItem(p, byProvider[p] ?? []))
                }
            }
            let theirs = order.filter { !$0.isFirstParty }
            let keyed = theirs.filter { byProvider[$0]?.first?.hasKey == true }
            let keyless = theirs.filter { byProvider[$0]?.first?.hasKey != true }
            // The backends you brought. Headed only when Notchi is above them —
            // on its own the run needs no label, and "Configured" over the whole
            // menu would be naming the only thing there is.
            if !keyed.isEmpty {
                if !houseModels.isEmpty {
                    menu.addItem(.separator())
                    menu.addItem(.sectionHeader(title: L("model.picker.configured")))
                }
                for p in keyed { menu.addItem(providerItem(p, byProvider[p] ?? [])) }
            }
            // Providers you'd have to set up first, under their own heading and
            // below everything callable — a "what a key would unlock" shelf.
            if !keyless.isEmpty {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                menu.addItem(.sectionHeader(title: L("model.picker.unconfigured")))
                for p in keyless { menu.addItem(providerItem(p, byProvider[p] ?? [])) }
            }
            if menu.items.isEmpty { fill(menu, with: []) }
            return menu
        }

        /// One provider: its name, a tick when it's the one in effect, and the model
        /// it's currently serving as the subtitle — so the active model reads off the
        /// top level without opening anything.
        private func providerItem(_ p: Provider, _ models: [PickerModel]) -> NSMenuItem {
            let item = NSMenuItem(title: p.displayName, action: nil, keyEquivalent: "")
            item.state = p == parent.selectedProvider ? .on : .off
            if #available(macOS 14.4, *),
               p == parent.selectedProvider,
               let current = models.first(where: { $0.info.id == parent.selectedID }) {
                item.subtitle = current.displayName
            }
            let sub = newMenu()
            fill(sub, with: models)
            item.submenu = sub
            return item
        }

        /// A provider's models, all of them, in ranked order. Notchi's top
        /// level holds only the Auto routers; Blend and the named models sit
        /// under "More models".
        private func fill(_ menu: NSMenu, with models: [PickerModel]) {
            guard !models.isEmpty else {
                let empty = NSMenuItem(title: L("model.picker.empty"), action: nil,
                                       keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
                return
            }
            let ranked = rankedWithinFamilies(models)
            let isAuto = { (m: PickerModel) in m.provider == .nono && m.info.id.hasPrefix("auto-") }
            let primary = ranked.filter { $0.provider != .nono || isAuto($0) }
            let moreModels = ranked.filter { $0.provider == .nono && !isAuto($0) }
            addRows(primary, to: menu)
            guard !moreModels.isEmpty else { return }
            if primary.isEmpty {
                addRows(moreModels, to: menu)
                return
            }
            menu.addItem(.separator())
            let more = NSMenuItem(title: L("model.picker.moreModels"), action: nil,
                                  keyEquivalent: "")
            let sub = newMenu()
            addRows(moreModels, to: sub)
            more.submenu = sub
            menu.addItem(more)
        }

        /// An aggregator CLI's menu runs its own models first and everything it
        /// resells after. Label the two runs so the boundary is visible instead of
        /// implied by ordering. A menu that is all one kind — every single-vendor
        /// CLI, every keyed vendor — gets no headings.
        ///
        /// A run taller than the display leaves rows below the screen's edge, so it
        /// is nested the way the top level nests providers: one submenu per vendor,
        /// and a vendor still too tall split by model series ("GPT 5.6", "GPT-6").
        private func addRows(_ models: [PickerModel], to menu: NSMenu, depth: Int = 0) {
            let groupings: [(PickerModel) -> (key: String, title: String)] = [vendorGroup, seriesGroup]
            if depth < groupings.count, models.count > rowsThatFit(models) {
                var order: [String] = []
                var titles: [String: String] = [:]
                var groups: [String: [PickerModel]] = [:]
                for m in models {
                    let g = groupings[depth](m)
                    if groups[g.key] == nil {
                        order.append(g.key)
                        titles[g.key] = g.title
                    }
                    groups[g.key, default: []].append(m)
                }
                guard order.count > 1 else {
                    addRows(models, to: menu, depth: depth + 1)
                    return
                }
                for key in order {
                    menu.addItem(groupItem(titles[key] ?? key, groups[key] ?? [], depth: depth + 1))
                }
                return
            }
            let house = models.filter(isHouseModel)
            let rest = models.filter { !isHouseModel($0) }
            guard !house.isEmpty, !rest.isEmpty,
                  let vendor = house.first?.info.vendor, !vendor.isEmpty else {
                for m in models { menu.addItem(modelItem(m)) }
                return
            }
            menu.addItem(.sectionHeader(title: L("model.picker.houseModels", vendor)))
            for m in house { menu.addItem(modelItem(m)) }
            menu.addItem(.sectionHeader(title: L("model.picker.otherModels")))
            for m in rest { menu.addItem(modelItem(m)) }
        }

        /// How many rows fit the display's height. Rows that carry a subtitle
        /// ("Add key", today's cap) are about twice as tall.
        private func rowsThatFit(_ models: [PickerModel]) -> Int {
            let tall: Bool
            if #available(macOS 14.4, *) {
                tall = models.contains { !$0.hasKey || $0.provider.isFirstParty }
            } else {
                tall = false
            }
            return max(8, Int((screenHeight - 40) / (tall ? 38 : 24)))
        }

        /// One nested group, drawn like `providerItem`: a tick when it holds the
        /// model in effect, and that model as the subtitle.
        private func groupItem(_ title: String, _ models: [PickerModel], depth: Int) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let current = models.first {
                $0.provider == parent.selectedProvider && $0.info.id == parent.selectedID
            }
            item.state = current == nil ? .off : .on
            if #available(macOS 14.4, *), let current {
                item.subtitle = current.displayName
            }
            let sub = newMenu()
            addRows(models, to: sub, depth: depth)
            item.submenu = sub
            return item
        }

        /// The lab behind the row — `OpenAI` for `openai/gpt-6-luna`.
        private func vendorGroup(_ model: PickerModel) -> (key: String, title: String) {
            let vendor = model.info.vendor.isEmpty
                ? ModelRatings.vendor(for: model.info.id, provider: model.provider)
                : model.info.vendor
            return (vendor.lowercased(), vendor)
        }

        /// The model name up to its version number — "GPT 5.6" for "GPT 5.6 Luna
        /// (Fast)". Hyphens and spaces compare equal, so "GPT-6" and "GPT 6" are
        /// one series. A name with no number is its own first word.
        private func seriesGroup(_ model: PickerModel) -> (key: String, title: String) {
            let title = model.displayName.components(separatedBy: " · ").first
                ?? model.displayName
            let normalized = title.lowercased()
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            if let range = normalized.range(of: #"^[^0-9]*[0-9]+(\.[0-9]+)?"#,
                                            options: .regularExpression) {
                let length = normalized.distance(from: range.lowerBound, to: range.upperBound)
                return (String(normalized[range]), String(title.prefix(length)))
            }
            let word = title.split(separator: " ").first.map(String.init) ?? title
            return (word.lowercased(), word)
        }

        /// Whether this row is a model its provider stands behind itself, rather
        /// than one it resells.
        ///
        /// Only the keyless CLI backends are asked. A keyed vendor endpoint serves
        /// a catalog full of things that aren't chat models at all (embeddings,
        /// TTS, image), which is exactly what the score floor is for — and the
        /// gateways resell everything, so they have no house model to find.
        private func isHouseModel(_ model: PickerModel) -> Bool {
            switch model.provider {
            // Single-vendor CLI backends: the whole catalog IS that vendor's own
            // lineup — the Grok CLI serves xAI's models, Codex OpenAI's, Claude
            // Code Anthropic's. There is no resold tail to fold away, and a
            // three-row menu behind a "More models" door is absurd.
            case .codex, .claudeCode, .grokCode:
                return true
            // The aggregator CLIs front other people's models too, so only the
            // ones their own company makes count.
            case .cursorCode:
                return CursorCLIService.vendor(forID: model.info.id) == "Cursor"
            // Notchi resells a lineup and serves Blend entries of its own. They
            // have no benchmark score to clear the floor with, and the floor
            // would put the model the app ships with behind "More models".
            case .nono:
                return ModelRatings.isNonoBlend(id: model.info.id,
                                                pricing: model.info.notchiPricing)
            default:
                return false
            }
        }

        /// Preserve the catalog's family order, but rank siblings by the same
        /// 1–100 cost-efficiency score shown on the detail card. A missing score is
        /// normal for an unbenchmarked model, so those rows stay stable at the end
        /// of their family rather than being assigned a made-up value.
        private func rankedWithinFamilies(_ models: [PickerModel]) -> [PickerModel] {
            var familyOrder: [String] = []
            var families: [String: [(offset: Int, model: PickerModel)]] = [:]
            for (offset, model) in models.enumerated() {
                let family = familyKey(model)
                if families[family] == nil { familyOrder.append(family) }
                families[family, default: []].append((offset, model))
            }
            // A provider's own models lead its menu. Ordering here is otherwise the
            // catalog's, which for an aggregator puts the house models wherever the
            // API happened to list them — below a dozen resold families, for the
            // providers whose own models are the point. A single-vendor CLI has
            // nothing but house models, so this leaves its order untouched.
            let house = Set(families.filter { _, rows in
                rows.contains { isHouseModel($0.model) }
            }.keys)
            let order = familyOrder.filter(house.contains)
                + familyOrder.filter { !house.contains($0) }
            return order.flatMap { family in
                (families[family] ?? []).sorted { a, b in
                    let av = Provider.modelStats(a.model.info.id)?.value
                    let bv = Provider.modelStats(b.model.info.id)?.value
                    switch (av, bv) {
                    case let (x?, y?) where x != y: return x > y
                    case (_?, nil):                 return true
                    case (nil, _?):                 return false
                    default:                        return a.offset < b.offset
                    }
                }.map(\.model)
            }
        }

        /// The leading product word is the family users scan: Claude, Gemini,
        /// GPT, Kimi, MiniMax, Qwen, and so on. Stop before a version digit or the
        /// first separator so Gemini and Gemma remain distinct while every Gemini
        /// generation still compares together.
        private func familyKey(_ model: PickerModel) -> String {
            let title = model.displayName.components(separatedBy: " · ").first
                ?? model.displayName
            let lower = title.lowercased()
            let boundary = lower.firstIndex { $0 == "-" || $0 == " " || $0.isNumber }
            return boundary.map { String(lower[..<$0]) } ?? lower
        }

        private func modelItem(_ m: PickerModel) -> NSMenuItem {
            let item = NSMenuItem(title: m.displayName, action: #selector(pick(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = Box(m)
            item.state = (m.provider == parent.selectedProvider
                          && m.info.id == parent.selectedID) ? .on : .off
            // A model whose provider has no key can still be picked — it just routes
            // to that provider's key setup instead of switching the backend, and says
            // so rather than sitting there greyed with no explanation. Pre-14.4 has no
            // subtitle to say it in, so the title carries it.
            // Ours wears the wallet: NO CREDIT when the balance is empty, or
            // today's cap.
            let wallet = m.provider.isFirstParty
                ? MainActor.assumeIsolated { ModelDetailCard.Wallet.current }
                : nil
            var note: String?
            if !m.hasKey {
                note = L("model.picker.addKey")
            } else if wallet?.state == .cappedForToday {
                note = L("nono.dailyCap")
            } else if wallet?.state == .empty,
                      let tagged = titleWithLowTag(m.displayName) {
                item.attributedTitle = tagged
            }
            if let note {
                if #available(macOS 14.4, *) {
                    item.subtitle = note
                } else {
                    item.title = "\(m.displayName)  ·  \(note)"
                }
            }
            return item
        }

        /// The row's title with `LowBalanceTag` after it, centred on the menu
        /// font's cap height.
        private func titleWithLowTag(_ title: String) -> NSAttributedString? {
            guard let image = MainActor.assumeIsolated({ LowBalanceTag.menuImage }) else {
                return nil
            }
            let font = NSFont.menuFont(ofSize: 0)
            let s = NSMutableAttributedString(string: title + "  ", attributes: [.font: font])
            let chip = NSTextAttachment()
            chip.image = image
            chip.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                 width: image.size.width, height: image.size.height)
            s.append(NSAttributedString(attachment: chip))
            return s
        }

        /// `representedObject` is `Any?`; `PickerModel` is a struct, so it rides in a
        /// class box rather than relying on bridging.
        private final class Box: NSObject {
            let model: PickerModel
            init(_ model: PickerModel) { self.model = model }
        }

        @objc private func pickDefault(_ sender: NSMenuItem) {
            parent.defaultOption?.onSelect()
        }

        @objc private func pick(_ sender: NSMenuItem) {
            guard let m = (sender.representedObject as? Box)?.model else { return }
            if m.hasKey {
                parent.onSelect(m.provider, m.info.id)
            } else {
                parent.onConfigure(m)
            }
        }
    }
}
// MARK: - Model detail card

/// What one model is, beside the menu that lists it.
///
/// The menu row carries the name and nothing else, on purpose: the figures that
/// decide a pick — how smart, how fast, how good a deal — are three numbers, and
/// three numbers crammed onto every row is a column of digits nobody can read
/// without a legend. So the menu stays a menu and the detail hangs off the
/// highlighted row, one model at a time, where each figure gets a label and a
/// meter instead of a bare integer.
///
/// The meters are the scale `ModelRatings` already defines (5 = the top of the
/// field, 1 = the bottom). Where Artificial Analysis has measured a model, the
/// bar comes from that measurement, ranked against the manifest's own lineup —
/// see `barScale` in `docs/api/model-stats.js` for why the lineup and not AA's
/// whole catalog. Where it hasn't, the bar falls back to the curated table, which
/// is the same scale by construction.
struct ModelDetailCard: View {
    let model: PickerModel
    /// The reading to draw *right now*, which mid-hover is somewhere between the
    /// last model's figures and this one's. See `Figures`.
    let figures: Figures
    /// Whether the pointer is over the first-party provider pill.
    ///
    /// Pushed in rather than sensed: the card cannot sense its own hover.
    /// `onHover` is fed by tracking areas, and this card lives beside a tracking
    /// `NSMenu` whose nested event loop delivers no mouse-moved events to other
    /// windows — and even if it flipped a `@State`, SwiftUI's update pass never
    /// gets a turn to redraw it (the same reason `figures` are pushed in frame by
    /// frame). So `ModelDetailPanel`'s pointer poll does the hit test against the
    /// control's screen frame and pushes the answer back in.
    let pillHovered: Bool
    /// Whether the pointer is over the add-credit row. Pushed in for the same
    /// reason as `pillHovered`.
    let addCreditHovered: Bool
    /// Whether the pointer is over Learn more, next to the balance.
    let learnMoreHovered: Bool
    /// What the wallet behind the first-party backend holds, or `nil`
    /// when the gateway has not answered yet — and on every other card, which
    /// has no wallet to report.
    ///
    /// A plain value rather than `NoNoAccount` itself: this card is rebuilt from
    /// a timer sixty times a second beside a tracking menu (see
    /// `ModelDetailPanel.render`), where an observable object would be both the
    /// wrong lifetime and a redraw nobody is there to service.
    let wallet: Wallet?
    /// Opens this model's provider in Settings. Only wired on the first-party
    /// pill — the qualifier tag on everyone else is a name, not a door.
    let onOpenProvider: () -> Void
    /// Screen frame of the first-party pill, so a native menu's click swallow
    /// can hit-test it. Empty when the pill is not on this card.
    let onPillFrame: (NSRect) -> Void
    /// Dollars the stepper is holding. Lives on the panel, not here: this
    /// view is rebuilt from a timer, and `@State` would reset every frame.
    let topUpUSD: Double
    /// Whether the amount stepper is out. Same unfold as Settings: Add credit
    /// first, the amount after a click.
    let showingAmount: Bool
    /// Whether the pointer is over the amount stepper. Pushed in for the same
    /// reason as `pillHovered`.
    let stepperHovered: Bool
    let onTopUpChange: (Double) -> Void
    /// Screen frame of the stepper, so a native menu's click swallow can
    /// hit-test minus and plus.
    let onStepperFrame: (NSRect) -> Void
    /// Collapsed: unfolds the stepper. Unfolded: opens Stripe for `topUpUSD`.
    let onAddCredit: () -> Void
    /// Screen frame of the Add button, for the same hit test as the pill.
    let onAddCreditFrame: (NSRect) -> Void
    /// Screen frame of Learn more, for the same hit test as the pill.
    let onLearnMoreFrame: (NSRect) -> Void
    /// Opened from a menu card that is in light mode (`menuCardLight`): the
    /// card takes the same white glass as that menu.
    var light = false

    /// Menu-adjacent, so it takes the corner radius of the things macOS pops up
    /// next to a menu rather than the tighter one a panel body uses.
    private static let shape = RoundedRectangle.modal

    /// The row title, split at the qualifier the catalogs append when a bare model
    /// name would collide across engines ("Gpt-5.6-terra · commandcode").
    ///
    /// Left whole it wraps wherever the column runs out, which strands the "·" on
    /// a line of its own and then truncates the engine — the separator is the
    /// narrowest thing on the line, so it is exactly where a greedy wrap lands.
    /// Split, the break is the one the name already implies.
    private var title: (name: String, qualifier: String?) {
        // The menu shows the catalog's short "Auto (NSR)"; the card spells the
        // abbreviation out.
        let displayName = model.displayName.replacingOccurrences(
            of: "(NSR)", with: "(\(L("model.detail.nono.host.any")))")
        let parts = displayName.components(separatedBy: " · ")
        guard parts.count > 1, let last = parts.last else { return (displayName, nil) }
        return (parts.dropLast().joined(separator: " · "), last)
    }

    /// AA's measurement first, the curated guess second. `ModelInfo.speed` and
    /// `.intelligence` are always populated (heuristic at worst), so these two
    /// meters are never absent; `value` has no curated equivalent and simply
    /// doesn't draw when unmeasured.
    ///
    /// The card draws whatever it is handed rather than reading these off the
    /// model, because the interesting positions are the ones *between* two models:
    /// hovering down the menu moves the meters and the gauge from where they were
    /// to where they belong instead of cutting between stills. `targetFigures` is
    /// where that travel ends; `ModelDetailPanel` drives it.
    static func targetFigures(for model: PickerModel) -> Figures {
        let stats = Provider.modelStats(model.info.id)
        return Figures(value: Double(stats?.value ?? 0),
                       speed: Double(stats?.speedBar ?? model.info.speed),
                       intelligence: Double(stats?.intelligenceBar ?? model.info.intelligence))
    }

    /// 1–100, and only ever measured — there is no curated stand-in for "how much
    /// intelligence per dollar", so an unmeasured model simply has no ring. Its
    /// *presence* doesn't animate: the ring is part of the card's layout, and a
    /// gauge shrinking away while the title reflows next to it reads as a glitch.
    /// An unmeasured model rests at 0, so a measured neighbour still counts up
    /// from nothing.
    static func hasValue(_ model: PickerModel) -> Bool {
        Provider.modelStats(model.info.id)?.value != nil
    }

    /// The three figures mid-travel: the gauge out of 100, the two meters out of 5.
    /// Continuous rather than the integers they come from — the whole point is the
    /// positions in between.
    struct Figures: Equatable {
        var value: Double = 0
        var speed: Double = 0
        var intelligence: Double = 0

        /// Straight-line blend. The easing lives in the driver, so this stays the
        /// one obvious thing.
        func lerp(to other: Figures, _ t: Double) -> Figures {
            Figures(value: value + (other.value - value) * t,
                    speed: speed + (other.speed - speed) * t,
                    intelligence: intelligence + (other.intelligence - intelligence) * t)
        }
    }

    /// What the card reports about the wallet, read off `NoNoAccount` once per
    /// render on the main actor and handed over as a value.
    struct Wallet: Equatable {
        enum State: Equatable {
            /// There is credit to spend. The figure is the fact.
            case funded
            /// Nothing left to spend. The figure says so on its own.
            case empty
            /// Blocked by today's ceiling with money still in the account. Not
            /// `empty`: telling someone with $18 left to buy more would send
            /// them to pay for something they already have.
            case cappedForToday
        }

        var state: State
        /// Under `Tokens.lowBalanceUSD`. Read off the settled balance, not the
        /// figure counting up on the card, so the add-credit row does not
        /// appear and vanish while the number travels.
        var low: Bool
        /// The settled balance is above zero and under a cent. Read off the
        /// settled balance for the same reason as `low`: the figure counting up
        /// from zero passes through sub-cent values on every open, and would
        /// flash "<" on its way to the real number.
        var subCent: Bool = false
        /// Dollars left in the wallet, printed as is.
        var balanceUSD: Double = 0

        @MainActor
        static var current: Wallet? {
            guard let snapshot = NoNoAccount.shared.snapshot else { return nil }
            let remaining = snapshot.credit.remainingUSD
            let low = remaining < Tokens.lowBalanceUSD
            let subCent = InlineSettingsView.isSubCent(remaining)
            if snapshot.isEmpty { return Wallet(state: .empty, low: true, balanceUSD: remaining) }
            if snapshot.cappedForToday {
                return Wallet(state: .cappedForToday, low: low, subCent: subCent,
                              balanceUSD: remaining)
            }
            return Wallet(state: .funded, low: low, subCent: subCent, balanceUSD: remaining)
        }

        /// Whether the card offers more credit. Not when capped for today —
        /// see `cappedForToday`.
        var offersCredit: Bool { state != .cappedForToday && low }
    }

    /// Ours, or someone else's. The card answers different questions for the
    /// two — see `walletWell`.
    private var isFirstParty: Bool { model.provider.isFirstParty }

    /// Both rates $0 — a free window, or a model the gateway gives away.
    /// Nothing on the card is billed then, and the banner above already says
    /// "Free until …", so `firstPartyContent` leaves off the rate line and the
    /// wallet rather than quoting $0 twice and a balance nothing draws down.
    static func isFree(_ model: PickerModel) -> Bool {
        guard let pricing = model.info.notchiPricing else { return false }
        return pricing.inputPerMTok == 0 && pricing.outputPerMTok == 0
            && (pricing.cachedInputPerMTok ?? 0) == 0
    }

    private var isFree: Bool { Self.isFree(model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isFirstParty, let sale = model.info.notchiPricing?.saleLineShort {
                saleBanner(sale, zone: model.info.notchiPricing?.saleZone)
            }
            content
                .padding(ModelDetailPanel.inset)
        }
        .frame(width: ModelDetailPanel.width(showingPurchase: !isFree
                                               && wallet?.offersCredit == true
                                               && showingAmount),
               alignment: .leading)
        .background {
            // Keep the companion genuinely transparent. A semantic `.menu`
            // `NSVisualEffectView` inside this detached panel resolves to a dense,
            // almost opaque fill; clear Liquid Glass with an integrated smoked
            // tint lets the app beneath visibly refract through the card instead.
            // 0.58 brings the glass luminance over a white page into the native
            // menu's range without adding a separate opaque veil.
            ZStack {
                if light {
                    LightMenuSlab(shape: Self.shape)
                } else {
                    Self.shape.fill(.clear)
                        .nativeGlass(in: Self.shape, tintOpacity: 0.58)
                    Self.shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.07)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75)
                }
            }
            .compositingGroup()
            // The card is the fullest view of a model there is — where a user
            // decides what to run. Ours is lit here too.
            .brandAura(in: Self.shape, active: model.provider.isFirstParty,
                       lineWidth: 1.2)
        }
        .environment(\.colorScheme, light ? .light : .dark)
    }

    /// The sale, as one line of light across the top of the card that fades
    /// into the glass below it. Same teal as the picker's discount tag.
    /// The zone at the end sits at half strength: it qualifies the time and
    /// shouldn't read as loud as it.
    private func saleBanner(_ text: String, zone: String?) -> some View {
        let teal = Tokens.sale
        let radius = Tokens.Radius.modal
        var line = AttributedString(text)
        if let zone, !zone.isEmpty, let range = line.range(of: zone, options: .backwards) {
            line[range].foregroundColor = teal.opacity(0.5)
        }
        return Text(line)
            .font(.sf(Tokens.TypeSize.caption, weight: .light))
            .foregroundStyle(teal)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(colors: [teal.opacity(0.20), teal.opacity(0.06), .clear],
                               startPoint: .top, endPoint: .bottom),
                in: UnevenRoundedRectangle(topLeadingRadius: radius,
                                           topTrailingRadius: radius,
                                           style: .continuous))
    }

    @ViewBuilder
    private var content: some View {
        if isFirstParty {
            firstPartyContent
        } else {
            VStack(alignment: .leading, spacing: 9) {
                header
                meters
            }
        }
    }

    /// How fast and how smart, on the same scale every other card draws them.
    private var meters: some View {
        VStack(alignment: .leading, spacing: 9) {
            Meter(title: L("model.detail.speed"), level: figures.speed, light: light)
            Meter(title: L("model.detail.intelligence"), level: figures.intelligence, light: light)
        }
    }

    /// Ours, kept plain: the name, one line of rates, then where it runs and
    /// what it is billed to. No gauge and no rules, so nothing on the card
    /// competes with the figures. A free model loses the rates and the wallet:
    /// both say "$0" and the banner already says it once — the two meters take
    /// their place, so the card still says something about the model.
    ///
    /// Speed and Intelligence are `ModelRatings`' read of an id, and on our own
    /// ids that read is a word in a name we chose ourselves ("flash"), so a
    /// card that quotes a price shows the remaining credit in their place.
    private var firstPartyContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VendorLogo(vendor: model.info.vendor, fallback: model.info.id)
                    .frame(width: 16, height: 16)
                Text(title.name)
                    .font(.sf(Tokens.TypeSize.form, weight: .medium))
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let qualifier = title.qualifier { pill(qualifier) }
            }

            if isFree { meters } else { prices }

            VStack(alignment: .leading, spacing: 2) {
                notes
                if !isFree { walletWell }
            }
        }
    }

    /// What a million tokens in and out cost against the balance, on one line:
    /// "In $0.04 · Out $0.20 /M".
    @ViewBuilder
    private var prices: some View {
        if let pricing = model.info.notchiPricing {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                price(L("nono.pricing.in"), pricing.inputPerMTok)
                Text("·").foregroundStyle(Tokens.text4)
                price(L("nono.pricing.out"), pricing.outputPerMTok)
                Text("/M").foregroundStyle(Tokens.text4)
            }
            .font(.sf(Tokens.TypeSize.meta))
            .lineLimit(1)
            .fixedSize()
        }
    }

    private func price(_ title: String, _ usd: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title).foregroundStyle(Tokens.text3)
            if usd == 0 {
                FreeTag()
            } else {
                InlineSettingsView.moneyText(usd, size: Tokens.TypeSize.label)
                    .foregroundStyle(Tokens.text1)
                    .monospacedDigit()
            }
        }
    }

    /// Where Notchi runs the model. Any sale is the banner at the top.
    private var notes: some View {
        VStack(alignment: .leading, spacing: 7) {
            switch ModelRatings.nonoHost(id: model.info.id, pricing: model.info.notchiPricing) {
            case .official:
                Note(title: L("model.detail.nono.host.official"))
            case .us:
                Note(title: L("model.detail.nono.host"))
            case .anyRegion:
                Note(title: L("model.detail.nono.host.any"))
            }
        }
    }

    /// The mark, the name, and — on a card whose name deliberately gives away no
    /// vendor — whose model it is.
    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                VendorLogo(vendor: model.info.vendor, fallback: model.info.id)
                    .frame(width: 20, height: 20)
                Text(title.name)
                    .font(.sf(Tokens.TypeSize.form, weight: .medium))
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                // A model on the user's own key names the provider it runs on;
                // the menu row only says BYOK.
                if title.qualifier != nil || !model.provider.isFirstParty {
                    HStack(spacing: 5) {
                        if !model.provider.isFirstParty { pill(model.providerName) }
                        if let qualifier = title.qualifier { pill(qualifier) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if Self.hasValue(model) { ValueRing(score: figures.value) }
        }
    }

    /// An outlined tag, not a filled chip: a small radius and a hairline, so the
    /// word sits on the card rather than in a lozenge of its own. The first-party
    /// pill is a control — hover brightens it, a click opens that provider in
    /// Settings — and reports its screen frame so a native menu can hit-test it
    /// while tracking (SwiftUI buttons do not receive the click then).
    private func pill(_ text: String, tappable: Bool = false) -> some View {
        let label = Tag(text: text, hovered: tappable && pillHovered, light: light)
        return Group {
            if tappable {
                Button(action: onOpenProvider) { label }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                    .contentShape(Tag.shape)
                    .background(ScreenFrameProbe(onChange: onPillFrame))
            } else {
                label
            }
        }
    }

    /// The pill's face. Also drawn on Settings → Pricing, so a model reads the
    /// same there as on this card.
    struct Tag: View {
        let text: String
        var hovered = false
        var light = false

        static let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        var body: some View {
            Text(text)
                .font(.sf(Tokens.TypeSize.caption, weight: .medium))
                .foregroundStyle(hovered ? Tokens.text1 : Tokens.text2)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .overlay(Self.shape.strokeBorder(
                    light ? Tokens.ink.opacity(hovered ? 0.32 : 0.18)
                          : Color.white.opacity(hovered ? 0.42 : 0.24),
                    lineWidth: 0.75))
        }
    }

    /// What the wallet holds, in the space the two meters take on every other
    /// card. Unit cost stays off this surface — it is not a customer-facing
    /// figure.
    ///
    /// Same register as Speed / Intelligence: label, figure, no well. Nothing
    /// draws until the gateway has answered — a card that says "no credit" for
    /// the length of one request is telling a paying user they have not paid.
    ///
    /// No rail: prepaid credit has no denominator, so a bar would have nothing
    /// to fill.
    @ViewBuilder
    private var walletWell: some View {
        if let wallet {
            // Settings' wallet card, one size down: the figure, then Add
            // credit. The amount stepper stays folded until that click.
            VStack(alignment: .leading, spacing: 6) {
                billingRow
                if wallet.offersCredit { purchaseRow }
                if wallet.state == .cappedForToday {
                    Text(L("nono.dailyCap"))
                        .font(.sf(Tokens.TypeSize.meta))
                        .foregroundStyle(Tokens.text4)
                }
            }
        }
    }

    /// Settings' Add-credit row: one button at rest, the stepper unfolding
    /// beside it so the next click is the purchase.
    private var purchaseRow: some View {
        HStack(spacing: 8) {
            if showingAmount {
                AmountStepper(
                    value: Binding(get: { topUpUSD }, set: onTopUpChange),
                    range: NoNoAccount.minimumTopUpUSD...NoNoAccount.maximumTopUpUSD,
                    lit: stepperHovered)
                .background(ScreenFrameProbe(onChange: onStepperFrame))
                .transition(.scale(scale: 0.86, anchor: .trailing).combined(with: .opacity))
            }

            Button(action: onAddCredit) {
                AddCreditButtonFace(title: showingAmount ? L("nono.addShort") : L("nono.add"),
                                    lit: addCreditHovered, compact: true)
            }
            .buttonStyle(GlassPressStyle())
            .background(ScreenFrameProbe(onChange: onAddCreditFrame))
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: showingAmount)
    }

    /// The balance, printed as the settings wallet prints it — the two are the
    /// same number in two places and must not disagree.
    private var balanceFigure: some View {
        Text(wallet?.subCent == true ? "<$0.01"
                                     : String(format: "$%.2f", wallet?.balanceUSD ?? 0))
        .font(.sf(Tokens.TypeSize.meta, weight: .medium))
        .foregroundStyle(Tokens.text1)
        .lineLimit(1)
        .fixedSize()
    }

    /// "Billed to Balance $6.94" and the arrow, one control: a click anywhere
    /// on the row opens this model's provider in Settings.
    private var billingRow: some View {
        Button(action: onOpenProvider) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("model.detail.nono.balance"))
                    .font(.sf(Tokens.TypeSize.meta))
                    .foregroundStyle(learnMoreHovered ? Tokens.text2 : Tokens.text3)
                    .lineLimit(1)
                    .fixedSize()
                balanceFigure
                Spacer(minLength: 4)
                Image(icon: "arrow.up.right")
                    .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                    .foregroundStyle(learnMoreHovered ? Tokens.text1 : Tokens.text4)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .accessibilityLabel(L("model.detail.learnMore"))
        .background(ScreenFrameProbe(onChange: onLearnMoreFrame))
    }

    /// Cost efficiency, in the corner rather than as a third meter.
    ///
    /// It doesn't belong on the same scale as the other two: speed and
    /// intelligence are properties of the model, and this is a verdict about the
    /// two of them against the price — a different kind of statement, and the one
    /// people skim for. A gauge reads as a score out of a fixed maximum, which is
    /// exactly what it is (1–100 against the manifest's lineup).
    ///
    /// The label rides the outside of the arc rather than sitting under it: a line
    /// of text below the gauge was a second element competing with the model name
    /// for the top of the card, and "Cost efficiency" set flat is wider than the
    /// gauge it belongs to. Curved, it is part of the same object.
    private struct ValueRing: View {
        /// Continuous while it travels; the number in the middle is this rounded,
        /// so it counts through every value on the way rather than jumping.
        let score: Double

        private static let size: CGFloat = 40
        private static let stroke: CGFloat = 4.5
        /// Three quarters of the way round, leaving the bottom open. A closed ring
        /// reads as a pie chart — a whole divided up — and this is a scale a value
        /// travels along, which is what the gap says. The label then sits in the
        /// gap, where the arc isn't.
        private static let sweep: CGFloat = 0.75
        /// `Arc` starts at 3 o'clock and runs clockwise, so it is rotated to begin
        /// at 7:30 for its ends to land either side of the gap.
        private static let start: Double = 135
        private static let labelFont = NSFont.systemFont(ofSize: Tokens.TypeSize.badge, weight: .semibold)
        /// Clear of the stroke's outer edge.
        private static let labelRadius: CGFloat = size / 2 + stroke / 2 + 5.5

        var body: some View {
            ZStack {
                ZStack {
                    Arc(sweep: Self.sweep)
                        .stroke(Tokens.accent.opacity(0.18),
                                style: StrokeStyle(lineWidth: Self.stroke, lineCap: .round))
                    Arc(sweep: Self.sweep * CGFloat(min(100, max(1, score)) / 100))
                        .stroke(Tokens.accent,
                                style: StrokeStyle(lineWidth: Self.stroke, lineCap: .round))
                }
                .rotationEffect(.degrees(Self.start))
                .frame(width: Self.size, height: Self.size)

                Text("\(Int(score.rounded()))")
                    .font(.brand(Tokens.TypeSize.reading))
                    // Counting through 8 → 9 → 10 must not shove the digits
                    // sideways on every frame.
                    .monospacedDigit()
                    .foregroundStyle(Tokens.text1)
                    // The gap is at the bottom, so the arc's optical centre sits a
                    // hair above its geometric one.
                    .offset(y: -1)

                CurvedText(text: L("model.detail.value"),
                           font: Self.labelFont,
                           radius: Self.labelRadius)
                    .foregroundStyle(Tokens.ink.opacity(0.50))
            }
            // Square so the arcs and the label share a centre — then the dead
            // strip underneath is taken back, because the label is on top and
            // nothing below the gauge's own radius is drawn. Left in, it sets the
            // height of the whole title row and opens a band above "Speed". The
            // larger overlap also lets Speed's label use the empty space left of
            // the gauge while its meter itself still clears the arc below.
            .frame(width: Self.labelRadius * 2 + 8, height: Self.labelRadius * 2 + 8)
            .padding(.bottom, -18)
        }
    }

    /// Text set along the top of a circle, reading left to right.
    ///
    /// Each glyph is measured and placed at its own angle rather than stepped by a
    /// constant: at this size a uniform step turns "COST EFFICIENCY" into visibly
    /// uneven spacing, because an `I` is a third the width of a `C`.
    ///
    /// It rides the top and not the bottom because the bottom is where the gauge's
    /// gap is: a line of text sitting in that gap closes the ring back up, which is
    /// the one thing the gap was opened for.
    ///
    /// Position and rotation are computed outright rather than composed from
    /// nested `rotationEffect`s. The composed version is shorter but easy to get
    /// mirrored: whether a positive angle
    /// carries a glyph left or right depends on a sign convention that is easy to
    /// reason about backwards and impossible to check by reading. Trig against a
    /// stated frame — origin at the centre, y downward, φ measured from the top and
    /// positive to the right — has one reading.
    private struct CurvedText: View {
        let text: String
        let font: NSFont
        let radius: CGFloat
        /// Extra advance per glyph. Set uppercase at 7.5pt, the default fit is too
        /// tight to read; it is folded into the measured widths rather than applied
        /// as SwiftUI `.tracking`, which would space the glyphs without the arc
        /// maths knowing about it.
        var tracking: CGFloat = 1.1

        var body: some View {
            let chars = Array(text)
            let widths = chars.map { c in
                NSAttributedString(string: String(c), attributes: [.font: font])
                    .size().width + tracking
            }
            let total = widths.reduce(0, +)
            ZStack {
                ForEach(chars.indices, id: \.self) { i in
                    // Signed arc distance from the run's midpoint to this glyph's
                    // centre — negative to the left, positive to the right.
                    let offset = widths[0..<i].reduce(0, +) + widths[i] / 2 - total / 2
                    let phi = Double(offset / radius)
                    Text(String(chars[i]))
                        .font(Font(font))
                        // Over the top, the tangent tilts down to the right — a
                        // clockwise turn, which is `rotationEffect`'s positive.
                        .rotationEffect(.radians(phi))
                        .offset(x: radius * sin(phi), y: -radius * cos(phi))
                }
            }
        }
    }

    /// A circle's first `sweep` of a turn, starting at 3 o'clock. Its own shape
    /// rather than `Circle().trim(…)` because a trimmed circle still strokes a
    /// full-circle path under the hood and `lineCap: .round` on a zero-length trim
    /// leaves a dot floating at the start — a score of 0 has to draw nothing.
    private struct Arc: Shape {
        let sweep: CGFloat

        func path(in rect: CGRect) -> Path {
            var p = Path()
            guard sweep > 0.001 else { return p }
            p.addArc(center: CGPoint(x: rect.midX, y: rect.midY),
                     radius: min(rect.width, rect.height) / 2,
                     startAngle: .degrees(0),
                     endAngle: .degrees(360 * Double(min(1, sweep))),
                     clockwise: false)
            return p
        }
    }

    /// The card's bar, without a scale on it: a lozenge of lit glass sliding
    /// along a groove cut into the panel.
    ///
    /// The glass here is *painted*, not sampled. A real `.glassEffect` at 7pt tall
    /// samples the same backdrop the card it sits on already samples, so it comes
    /// out as a flat grey slot — the same reason `ManageMenuRowStyle` gave up on a
    /// material for its hover wash. What actually reads as glass at this size is
    /// the lighting: a top edge in shadow and a bottom edge catching light for the
    /// groove, and for the run a vertical falloff plus one specular sliver and a
    /// little spill onto the track around it.
    ///
    /// `Meter` is this with ticks and a title on it, sharing its `groove` and
    /// `lozenge`.
    private struct GlassBar: View {
        /// 0–1 of the track.
        let fraction: Double
        var light = false

        static let height: CGFloat = 7

        var body: some View {
            GeometryReader { geo in
                let raw = geo.size.width * CGFloat(min(1, max(0, fraction)))
                // Any nonzero fraction, however small, still shows a mark. Below
                // its own height the lozenge is a squashed disc, so that height is
                // the floor.
                let filled = fraction > 0 ? max(Self.height, raw) : 0
                ZStack(alignment: .leading) {
                    Self.groove(light: light)
                    if filled > 0 { Self.lozenge(light: light).frame(width: filled) }
                }
            }
            .frame(height: Self.height)
        }

        /// The track, carved rather than drawn: dark inside, its top edge holding
        /// the shadow of the lip above it and its bottom edge catching the light
        /// that made it — which is the whole of what tells an eye "recessed".
        /// On the light card the same groove in ink: a faint well, its top
        /// edge a little darker.
        @ViewBuilder
        static func groove(light: Bool) -> some View {
            if light {
                Capsule(style: .continuous)
                    .fill(Tokens.ink.opacity(0.08))
                    .overlay(
                        Capsule(style: .continuous).strokeBorder(
                            LinearGradient(colors: [Tokens.ink.opacity(0.16), Tokens.ink.opacity(0.04)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75)
                    )
            } else {
                groove
            }
        }

        private static var groove: some View {
            Capsule(style: .continuous)
                .fill(Color.black.opacity(0.40))
                .overlay(
                    Capsule(style: .continuous).strokeBorder(
                        LinearGradient(colors: [.black.opacity(0.8), .black.opacity(0.35),
                                                .white.opacity(0.24)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
                )
        }

        /// The filled run: white, but lit rather than flat — brighter along the top
        /// where the light lands, falling off toward the bottom, one soft specular
        /// band just inside the top edge, and a faint spill onto the groove so the
        /// run sits *in* the track instead of on it.
        /// On the light card the run is ink, falling off toward the bottom.
        @ViewBuilder
        static func lozenge(light: Bool) -> some View {
            if light {
                Capsule(style: .continuous)
                    .fill(LinearGradient(colors: [Tokens.ink.opacity(0.62), Tokens.ink.opacity(0.48)],
                                         startPoint: .top, endPoint: .bottom))
            } else {
                lozenge
            }
        }

        private static var lozenge: some View {
            Capsule(style: .continuous)
                .fill(LinearGradient(colors: [.white.opacity(0.36),
                                              .white.opacity(0.24),
                                              .white.opacity(0.13)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(
                    Capsule(style: .continuous)
                        .fill(LinearGradient(colors: [.white.opacity(0.58), .white.opacity(0)],
                                             startPoint: .top, endPoint: .bottom))
                        // Inset off every edge so it reads as a reflection floating
                        // in the glass, not as a second stripe drawn on top of it.
                        .padding(.horizontal, 1.6)
                        .padding(.top, 0.7)
                        .padding(.bottom, Self.height * 0.5)
                        .blur(radius: 0.7)
                        .blendMode(.plusLighter)
                )
                .overlay(
                    Capsule(style: .continuous).strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.06)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.5)
                )
                .shadow(color: .white.opacity(0.08), radius: 2.5)
                .shadow(color: .black.opacity(0.24), radius: 1.5, y: 0.5)
        }
    }

    /// One labelled 1–5 meter: `GlassBar` with ticks at the segment joins, so the
    /// level is countable and not just a length.
    private struct Meter: View {
        let title: String
        /// 0–5, continuous while it travels between two models' whole levels.
        let level: Double
        var light = false

        private static let height: CGFloat = GlassBar.height

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.sf(Tokens.TypeSize.meta))
                    .foregroundStyle(Tokens.text3)
                GeometryReader { geo in
                    let w = geo.size.width
                    let filled = w * CGFloat(min(5, max(0, level)) / 5)
                    ZStack(alignment: .leading) {
                        GlassBar.groove(light: light)
                        // Below its own height the capsule is a squashed disc, not
                        // a lozenge, and the specular sliver inside it collapses to
                        // a dot — an empty meter shows the groove and nothing else.
                        if filled >= Self.height * 0.5 {
                            GlassBar.lozenge(light: light).frame(width: filled)
                        }
                        ForEach(1..<5, id: \.self) { i in
                            let x = w * CGFloat(i) / 5
                            Circle()
                                // A tick inside the filled run has to knock out of
                                // it, not sit on top in the same white. Both sides
                                // are pitched to be findable rather than read: the
                                // bar's length is the figure, and ticks loud enough
                                // to count first turn it into a row of dots.
                                .fill(x <= filled
                                      ? (light ? Color.white.opacity(0.45) : Color.black.opacity(0.20))
                                      : Tokens.ink.opacity(light ? 0.22 : 0.18))
                                .frame(width: 2, height: 2)
                                .offset(x: x - 1)
                        }
                    }
                }
                .frame(height: Self.height)
            }
        }
    }

    struct Note: View {
        let title: String

        var body: some View {
            Text(title)
                .font(.sf(Tokens.TypeSize.meta))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Tokens.text3)
        }
    }
}

/// Reports a SwiftUI view's screen frame. Used by the first-party pill so a
/// native menu's swallowed click can hit-test a control that never receives the
/// event itself.
private struct ScreenFrameProbe: NSViewRepresentable {
    var onChange: (NSRect) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ProbeView: NSView {
        var onChange: ((NSRect) -> Void)?

        override func layout() {
            super.layout()
            report()
        }

        override func viewDidMoveToWindow() { report() }

        func report() {
            guard let window, !bounds.isEmpty else { return }
            onChange?(window.convertToScreen(convert(bounds, to: nil)))
        }
    }
}

/// The window the card lives in.
///
/// A borderless non-activating panel rather than anything attached to the menu,
/// because `NSMenu` has no accessory view and no public frame — it is not a view
/// hierarchy you can hang something off. So the card is its own window, parked
/// against whichever menu window is currently furthest right (the open submenu),
/// and torn down when tracking ends.
///
/// The card behaves like menu-adjacent reference material and disappears as soon
/// as the pointer leaves the model menu that produced it.
final class ModelDetailPanel {
    /// There can be several SwiftUI presenter coordinators over the app's lifetime,
    /// but only one native menu can be tracked at a time. Sharing the panel prevents
    /// an old coordinator from stranding its window and a later panel from treating
    /// that orphan as the menu it should anchor beside.
    static let shared = ModelDetailPanel()

    /// Wide enough for a two-word model name beside the gauge, and no wider — the
    /// card hangs off a menu and is read at a glance, not settled into.
    static let width: CGFloat = 192
    /// Extra room for the amount stepper + Add, which is the Settings row
    /// sitting under the balance. 192 clips that HStack.
    static let purchaseWidth: CGFloat = 220
    static func width(showingPurchase: Bool) -> CGFloat {
        showingPurchase ? purchaseWidth : width
    }
    /// Same inset on all four sides of the glass.
    static let inset: CGFloat = 16
    /// Clear of the menu's shadow without reading as a separate thing.
    private static let gap: CGFloat = 6

    private var panel: NSPanel?
    private var host: NSHostingView<ModelDetailCard>?
    private var model: PickerModel?
    private var anchorFrame: NSRect?
    private var hoverTimer: Timer?
    /// Recent pointer positions, oldest first, for reading which way it is moving.
    private var trail: [(time: CFTimeInterval, point: NSPoint)] = []
    /// Where the pointer last was over the menu. The corridor to the card is
    /// measured from here.
    private var lastMenuPoint: NSPoint?
    /// When the row that put this card up was left with no other row taking
    /// over; nil while a row holds the card.
    private var orphanedAt: CFTimeInterval?
    /// When the pointer went somewhere that is neither the menu, the card, nor
    /// the corridor between them.
    private var strayedAt: CFTimeInterval?
    /// A row the pointer crossed on its way to the card. It replaces the card's
    /// model only if the pointer stops on it.
    private var pending: (model: PickerModel, anchor: NSRect?)?
    private var clickMonitor: Any?
    /// The menu that put the card up is in light mode (`menuCardLight`).
    private var light = false

    /// What the card is drawing, and the travel it is on. See `tick()`.
    private var figures = ModelDetailCard.Figures()
    private var travelFrom = ModelDetailCard.Figures()
    private var travelTo = ModelDetailCard.Figures()
    private var travelStart: CFTimeInterval = 0
    /// The pointer poll's verdict on the first-party provider pill, pushed into
    /// the card.
    private var pillHovered = false
    /// Screen frame of that pill, written by `ScreenFrameProbe` after layout.
    private var pillFrame: NSRect = .zero
    /// Same pair for the add-credit row under a low balance.
    private var addCreditHovered = false
    private var addCreditFrame: NSRect = .zero
    /// Same pair for Learn more, next to the balance.
    private var learnMoreHovered = false
    private var learnMoreFrame: NSRect = .zero
    /// The amount stepper beside Add. Hover lights the capsule; the frame is
    /// split into minus / plus for a swallowed native-menu click.
    private var stepperHovered = false
    private var stepperFrame: NSRect = .zero
    /// Held across hover so nudging $10 then leaving the row does not snap back.
    private var topUpUSD: Double = 5
    /// The amount stepper stays folded until Add credit is clicked.
    private var showingAmount = false
    /// The native `NSMenu` currently tracking, if any. Clicks on this panel are
    /// swallowed for its lifetime so they don't end tracking; `nil` for the
    /// custom SwiftUI menus, which receive the click themselves.
    private weak var trackedMenu: NSMenu?
    private var ticker: Timer?
    /// Long enough to read as movement, short enough that a fast scan down the
    /// menu never waits on it — a new row retargets mid-flight anyway.
    private static let travel: CFTimeInterval = 0.34
    /// How far back the pointer's direction is read. A slow drag moves one point
    /// every few frames, so a shorter window would read it as standing still.
    private static let trailWindow: CFTimeInterval = 0.25
    /// How long a left row can go without a successor before the card goes. The
    /// gap between two rows is crossed within this.
    private static let orphanDelay: CFTimeInterval = 0.12
    /// How long the pointer can be off the menu, the card, and the corridor
    /// between them before the card goes.
    private static let strayDelay: CFTimeInterval = 0.2
    /// Height added above and below the card when judging whether the pointer
    /// is moving toward it.
    private static let aimSlack: CGFloat = 24

    /// `beside` is supplied by custom SwiftUI menus, whose window is not an
    /// `NSMenu` window and therefore cannot be discovered by `menuFrame`. Native
    /// model menus leave it nil and keep using the window scan below.
    func show(_ model: PickerModel, beside explicitAnchor: NSRect? = nil, light: Bool = false) {
        self.light = light
        let location = NSEvent.mouseLocation
        note(location)
        orphanedAt = nil
        // A row entered while the pointer is moving toward the card is being
        // crossed, not chosen. The card keeps the row it came from; the poll
        // switches to this one if the pointer stops here.
        if panel?.isVisible == true, let shown = self.model, shown.id != model.id,
           isHeadingToCard(location) {
            pending = (model, explicitAnchor)
            return
        }
        pending = nil
        present(model, beside: explicitAnchor)
    }

    private func present(_ model: PickerModel, beside explicitAnchor: NSRect?) {
        hoverTimer?.invalidate()
        hoverTimer = nil
        // A card coming back from hidden starts from nothing — the gauge sweeps up
        // and the counters count. Row to row it carries on from whatever is
        // currently on screen instead.
        let appearing = panel?.isVisible != true
        if appearing || self.model?.id != model.id {
            retarget(to: ModelDetailCard.targetFigures(for: model), fromZero: appearing)
        }
        self.model = model
        if !model.provider.isFirstParty {
            pillFrame = .zero
            addCreditFrame = .zero
            stepperFrame = .zero
            learnMoreFrame = .zero
        }
        if let explicitAnchor {
            anchorFrame = explicitAnchor
        } else if let menu = menuFrame(excluding: panel) {
            anchorFrame = menu
        }
        let location = NSEvent.mouseLocation
        if anchorFrame?.contains(location) == true { lastMenuPoint = location }
        render()
        scheduleHoverCheck()
        installClickMonitor()
        fetchPlanIfNeeded(for: model)
    }

    /// Ask the gateway what the wallet holds, the first time a card for
    /// our own backend opens.
    ///
    /// The settings pane fetches this on appearance, but the picker is reachable
    /// without ever opening settings — and until the account has answered, the
    /// card deliberately draws no wallet block at all rather than guessing.
    /// The answer lands on the main actor and re-renders whatever card is up,
    /// which is the same card unless the pointer has already moved on.
    private func fetchPlanIfNeeded(for model: PickerModel) {
        guard model.provider.isFirstParty else { return }
        guard MainActor.assumeIsolated({ ModelDetailCard.Wallet.current == nil }) else { return }
        Task { @MainActor in
            await NoNoAccount.shared.load()
            guard self.model?.provider.isFirstParty == true else { return }
            self.retarget(to: ModelDetailCard.targetFigures(for: model), fromZero: true)
            self.render()
        }
    }

    /// Aim the figures somewhere new. Mid-flight the reading currently *drawn* is
    /// the new starting point, so running down the menu keeps moving rather than
    /// snapping back to the last model's resting numbers first.
    private func retarget(to target: ModelDetailCard.Figures, fromZero: Bool) {
        travelFrom = fromZero ? ModelDetailCard.Figures() : figures
        travelTo = target
        figures = travelFrom
        travelStart = CACurrentMediaTime()
        guard travelFrom != travelTo else { stopTicker(); return }
        startTicker()
    }

    /// The card sits beside a tracking `NSMenu`, whose nested event loop never gives
    /// SwiftUI's animation pass a turn — the same reason `render()` lays out by
    /// hand. So the travel is stepped from a timer scheduled in the common run loop
    /// modes (`NSEventTrackingRunLoopMode` is one), and every frame is pushed into
    /// the hosting view explicitly.
    private func startTicker() {
        guard ticker == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard model != nil else { stopTicker(); return }
        let t = min(1, max(0, (CACurrentMediaTime() - travelStart) / Self.travel))
        // Ease out cubic: leaves at speed, settles without overshoot. A spring
        // would carry a meter past its own end cap and the gauge past 100, which
        // at this size reads as a glitch rather than as bounce.
        figures = travelFrom.lerp(to: travelTo, 1 - pow(1 - t, 3))
        if t >= 1 {
            figures = travelTo
            stopTicker()
        }
        render(reposition: false)
    }

    private func render(reposition: Bool = true) {
        guard let model else { return }
        // Read once per frame on the main actor, where every caller of `render`
        // already is (the menu delegate, and a timer scheduled on the main run
        // loop).
        let wallet = MainActor.assumeIsolated { ModelDetailCard.Wallet.current }
        // A free model's card draws no wallet at all (see `firstPartyContent`),
        // so nothing under the balance is there to hold a frame either.
        let walletRows = model.provider.isFirstParty && !ModelDetailCard.isFree(model)
        // A row that isn't drawn leaves no probe to clear its frame.
        if !(walletRows && wallet?.offersCredit == true && showingAmount) {
            stepperFrame = .zero
            stepperHovered = false
        }
        if !(walletRows && wallet?.offersCredit == true) {
            addCreditFrame = .zero
            addCreditHovered = false
        }
        if !(walletRows && wallet != nil) {
            learnMoreFrame = .zero
            learnMoreHovered = false
        }
        let card = ModelDetailCard(
            model: model, figures: figures,
            pillHovered: pillHovered,
            addCreditHovered: addCreditHovered, learnMoreHovered: learnMoreHovered,
            wallet: wallet,
            onOpenProvider: { [weak self] in self?.openProviderSettings() },
            onPillFrame: { [weak self] in self?.pillFrame = $0 },
            topUpUSD: topUpUSD, showingAmount: showingAmount,
            stepperHovered: stepperHovered,
            onTopUpChange: { [weak self] in self?.setTopUpUSD($0) },
            onStepperFrame: { [weak self] in self?.stepperFrame = $0 },
            onAddCredit: { [weak self] in self?.addCreditTapped() },
            onAddCreditFrame: { [weak self] in self?.addCreditFrame = $0 },
            onLearnMoreFrame: { [weak self] in self?.learnMoreFrame = $0 },
            light: light
        )
        let host = self.host ?? {
            let h = NSHostingView(rootView: card)
            self.host = h
            return h
        }()
        host.rootView = card
        let panel = self.panel ?? makePanel(hosting: host)
        panel.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        // Menu tracking runs its own event loop, which SwiftUI's normal update
        // pass does not get a turn in — lay out by hand or the card shows the
        // previous model's numbers at the previous model's height.
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        // An animation frame only redraws inside a card that is already placed;
        // re-deriving the frame and re-ordering the window sixty times a second
        // would fight the menu for stacking order for no visible gain.
        if reposition || panel.frame.size != size {
            guard let frame = position(size: size, besides: anchorFrame) else { return }
            panel.setFrame(frame, display: true)
        }
        if reposition || !panel.isVisible { panel.orderFrontRegardless() }
        panel.displayIfNeeded()
        // `displayIfNeeded` only marks the layer; the commit that puts it on screen
        // rides the run loop, and the menu's nested loop doesn't get to ours. Push
        // the transaction through by hand or a repaint that changes no geometry —
        // the hover wash, a counter that keeps its width — sits invisible until the
        // menu closes.
        CATransaction.flush()
    }

    func hide() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        trail.removeAll()
        lastMenuPoint = nil
        orphanedAt = nil
        strayedAt = nil
        pending = nil
        removeClickMonitor()
        stopTicker()
        figures = ModelDetailCard.Figures()
        pillHovered = false
        pillFrame = .zero
        addCreditHovered = false
        addCreditFrame = .zero
        learnMoreHovered = false
        learnMoreFrame = .zero
        stepperHovered = false
        stepperFrame = .zero
        showingAmount = false
        panel?.orderOut(nil)
        model = nil
        anchorFrame = nil
    }

    /// True when `window` is this card — the custom recents menu treats a click
    /// here as still using the menu, not as click-away.
    func owns(_ window: NSWindow?) -> Bool {
        window != nil && window === panel
    }

    /// Swallow clicks on this card while `menu` is tracking, so they don't end
    /// the nested event loop. Custom SwiftUI menus leave this unset.
    func retainParentMenu(_ menu: NSMenu) { trackedMenu = menu }
    func releaseParentMenu() { trackedMenu = nil }

    /// Menu delegate callbacks cover row-to-row movement. The pointer can also leave
    /// the entire native menu while its last item remains highlighted, so keep a
    /// lightweight location watch running for the lifetime of the visible card.
    /// The valid region is the menu, the card, and the corridor between them;
    /// see `poll()`.
    private func scheduleHoverCheck() {
        hoverTimer?.invalidate()
        let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] timer in
            guard let self, self.model != nil else {
                timer.invalidate()
                return
            }
            self.poll()
        }
        // `NSMenu` owns a nested event-tracking loop while it is open. A main-queue
        // delayed block can wait until that loop ends, which made the card appear to
        // gain hover only after the menu closed. Common mode runs during tracking.
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    /// One pointer check.
    /// - Over the card: the card stays, and a row crossed on the way is dropped.
    /// - Over the menu: a crossed row takes over once the pointer stops moving
    ///   toward the card; with no row under it, the card goes after
    ///   `orphanDelay` unless the pointer is moving toward the card.
    /// - In the corridor between the two: the card stays.
    /// - Anywhere else: the card goes after `strayDelay`.
    private func poll() {
        let now = CACurrentMediaTime()
        let location = NSEvent.mouseLocation
        note(location, at: now)
        if panel?.frame.contains(location) == true {
            strayedAt = nil
            pending = nil
        } else if anchorFrame?.contains(location) == true {
            strayedAt = nil
            lastMenuPoint = location
            let heading = isHeadingToCard(location)
            if let next = pending, !heading {
                pending = nil
                present(next.model, beside: next.anchor)
                return
            }
            if let orphanedAt, now - orphanedAt >= Self.orphanDelay, !heading {
                hide()
                return
            }
        } else if isInCorridor(location) {
            strayedAt = nil
        } else {
            let since = strayedAt ?? now
            strayedAt = since
            if now - since >= Self.strayDelay {
                hide()
                return
            }
        }
        refreshHover()
    }

    private func note(_ point: NSPoint, at now: CFTimeInterval = CACurrentMediaTime()) {
        trail.append((now, point))
        trail.removeAll { now - $0.time > Self.trailWindow }
    }

    /// The card's edge that faces the menu.
    private func nearEdge(of card: NSRect, from menu: NSRect) -> CGFloat {
        card.midX >= menu.midX ? card.minX : card.maxX
    }

    /// Whether the pointer has moved within the trail window and now lies inside
    /// the triangle from where it was to the card's near corners.
    private func isHeadingToCard(_ p: NSPoint) -> Bool {
        guard let panel, panel.isVisible, let menu = anchorFrame,
              let from = trail.first?.point,
              hypot(p.x - from.x, p.y - from.y) >= 1 else { return false }
        let card = panel.frame
        let x = nearEdge(of: card, from: menu)
        return Self.triangle(from,
                             NSPoint(x: x, y: card.maxY + Self.aimSlack),
                             NSPoint(x: x, y: card.minY - Self.aimSlack),
                             contains: p)
    }

    /// The way from the menu to the card: the strip between their facing edges,
    /// and the triangle from where the pointer left the menu to the card's near
    /// corners, which covers leaving the menu below its bottom edge toward a
    /// card that hangs lower.
    private func isInCorridor(_ p: NSPoint) -> Bool {
        guard let menu = anchorFrame, let card = panel?.frame else { return false }
        let near = nearEdge(of: card, from: menu)
        let facing = card.midX >= menu.midX ? menu.maxX : menu.minX
        let bottom = max(menu.minY, card.minY)
        let top = min(menu.maxY, card.maxY)
        let strip = NSRect(x: min(near, facing), y: bottom,
                           width: abs(near - facing), height: max(0, top - bottom))
        if strip.contains(p) { return true }
        guard let origin = lastMenuPoint else { return false }
        return Self.triangle(origin,
                             NSPoint(x: near, y: card.maxY),
                             NSPoint(x: near, y: card.minY),
                             contains: p)
    }

    private static func triangle(_ a: NSPoint, _ b: NSPoint, _ c: NSPoint,
                                 contains p: NSPoint) -> Bool {
        func side(_ p1: NSPoint, _ p2: NSPoint, _ p3: NSPoint) -> CGFloat {
            (p1.x - p3.x) * (p2.y - p3.y) - (p2.x - p3.x) * (p1.y - p3.y)
        }
        let d1 = side(p, a, b), d2 = side(p, b, c), d3 = side(p, c, a)
        let negative = d1 < 0 || d2 < 0 || d3 < 0
        let positive = d1 > 0 || d2 > 0 || d3 > 0
        return !(negative && positive)
    }

    private func refreshHover() {
        guard let panel, panel.isVisible else { return }
        let location = NSEvent.mouseLocation
        // During native menu tracking the window server can keep reporting the menu
        // as the window under the pointer even though this higher-level panel is
        // visibly in front. The panel owns its whole frame, so use its geometry as
        // the source of truth and keep hover live before the menu closes.
        let pill = pillFrame.contains(location)
        let addCredit = addCreditFrame.contains(location)
        let learnMore = learnMoreFrame.contains(location)
        let stepper = stepperFrame.contains(location)
        guard pill != pillHovered
                || addCredit != addCreditHovered || learnMore != learnMoreHovered
                || stepper != stepperHovered else { return }
        pillHovered = pill
        addCreditHovered = addCredit
        learnMoreHovered = learnMore
        stepperHovered = stepper
        render(reposition: false)
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            guard let self, self.owns(event.window) else { return event }
            // A native menu's tracking loop treats any outside mouse-down as
            // "done". Swallow those events so the menu stays up; handle the
            // actual controls ourselves because SwiftUI never sees the click.
            guard self.trackedMenu != nil else { return event }
            if event.type == .leftMouseDown { self.handleClick(at: NSEvent.mouseLocation) }
            return nil
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    private func handleClick(at location: NSPoint) {
        if pillFrame.contains(location) || learnMoreFrame.contains(location) {
            openProviderSettings()
            return
        }
        if stepperFrame.contains(location) {
            let button = AmountStepper.buttonWidth
            if location.x < stepperFrame.minX + button {
                nudgeTopUp(-1)
            } else if location.x > stepperFrame.maxX - button {
                nudgeTopUp(1)
            }
            return
        }
        if addCreditFrame.contains(location) {
            addCreditTapped()
            return
        }
    }

    private func openProviderSettings() {
        guard let provider = model?.provider, provider.isFirstParty else { return }
        hide()
        trackedMenu?.cancelTracking()
        NotificationCenter.default.post(
            name: .openProviderSettingsRequested,
            object: nil,
            userInfo: ["provider": provider.rawValue]
        )
    }

    private func setTopUpUSD(_ value: Double) {
        let range = NoNoAccount.minimumTopUpUSD...NoNoAccount.maximumTopUpUSD
        let next = min(range.upperBound, max(range.lowerBound, value))
        guard next != topUpUSD else { return }
        topUpUSD = next
        render(reposition: false)
    }

    private func nudgeTopUp(_ direction: Double) {
        setTopUpUSD(AmountStepper.nudged(
            topUpUSD, by: direction,
            range: NoNoAccount.minimumTopUpUSD...NoNoAccount.maximumTopUpUSD))
    }

    /// Collapsed: unfold the stepper. Unfolded: checkout.
    private func addCreditTapped() {
        if showingAmount {
            purchaseCredit()
        } else {
            showingAmount = true
            render()
        }
    }

    /// Stripe checkout for the stepper's amount. The picker closes; the
    /// browser opens. Credit lands when the webhook does, same as Settings.
    private func purchaseCredit() {
        let amount = topUpUSD
        let previous = MainActor.assumeIsolated {
            NoNoAccount.shared.snapshot?.credit.grantedUSD ?? 0
        }
        hide()
        trackedMenu?.cancelTracking()
        // The recents card is a child window. Waiting on the binding leaves
        // it on top until that animation ends. Drop it on this click.
        MenuCardWindow.dismissOpen()
        Task { @MainActor in
            await NoNoAccount.shared.buyCredit(amountUSD: amount)
            await NoNoAccount.shared.awaitCredit(boughtAbove: previous)
        }
    }

    /// The row that put the card up was left. `poll()` decides when the card
    /// goes: a new row taking over cancels this, and a pointer moving toward
    /// the card or already on it keeps it.
    func scheduleHide() {
        guard model != nil else { return }
        pending = nil
        if orphanedAt == nil { orphanedAt = CACurrentMediaTime() }
    }

    private func makePanel(hosting host: NSHostingView<ModelDetailCard>) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.contentView = host
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        // One notch above the menus themselves, so a card that does overlap a
        // shadow lands on top of it rather than under.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        p.ignoresMouseEvents = false
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel = p
        return p
    }

    /// The open menu's frame, found by scanning for the window the menu is drawn
    /// in — `NSMenu` publishes no frame of its own.
    ///
    /// Furthest-right wins because that is the deepest open submenu, which is the
    /// one holding the highlighted row. Our own panel is excluded by number: it
    /// sits at a menu-ish level too and would otherwise leapfrog itself further
    /// right on every highlight.
    private func menuFrame(excluding mine: NSPanel?) -> NSRect? {
        let skip = mine?.windowNumber
        return NSApp.windows
            .filter { w in
                w.isVisible && w.windowNumber != skip
                    && w.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                    && w.frame.width > 60 && w.frame.height > 40
            }
            .max { $0.frame.maxX < $1.frame.maxX }?
            .frame
    }

    /// Right of the menu, top-aligned with it; flipped to the left when the right
    /// edge of the screen is closer than the card is wide, and pushed back up when
    /// a long menu would otherwise hang the card off the bottom.
    private func position(size: NSSize, besides menu: NSRect?) -> NSRect? {
        guard let menu else { return nil }
        let screen = (NSScreen.screens.first { $0.frame.intersects(menu) } ?? NSScreen.main)?
            .visibleFrame ?? .zero
        var x = menu.maxX + Self.gap
        if x + size.width > screen.maxX { x = menu.minX - Self.gap - size.width }
        x = max(screen.minX, min(x, screen.maxX - size.width))
        var y = menu.maxY - size.height
        y = max(screen.minY, min(y, screen.maxY - size.height))
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }
}

// MARK: - Catalog store

/// The catalog every picker reads: what each provider serves, which of those models
/// survive the fold, and which providers are callable at all.
///
/// It's a session-wide store rather than per-view state because the picker has two
/// front doors — the settings chip and the panel's ⌘⇧I summon — and a per-view cache
/// would re-fetch (and re-fold) the whole catalog for each of them.
@MainActor
final class ModelCatalogStore: ObservableObject {
    static let shared = ModelCatalogStore()

    /// Live `/v1/models` results per provider. Absent = the provider falls back to its
    /// bundled shortlist (`Provider.availableModels`).
    @Published private(set) var liveByProvider: [Provider: [ModelInfo]] = [:]
    /// OpenRouter's usage-ranked ids — what its fold keeps.
    @Published private(set) var featuredByProvider: [Provider: Set<String>] = [:]
    /// Claude Code alias → concrete model id ("opus" → "claude-opus-4-8"), from
    /// `ClaudeCLIService`'s probe. The detail pane shows it as a fact row so the
    /// alias rows still say what they actually run. Empty until a probe lands.
    @Published private(set) var claudeResolved: [String: String] = [:]
    /// Guards against a second picker-open kicking off a duplicate probe run
    /// while the first (seconds of CLI spawns) is still in flight.
    private var claudeResolveInFlight = false

    /// Bumped when a CLI's launch resolution lands. Availability reads are
    /// non-blocking (`resolvedBinaryIfReady`), so a view that rendered before the
    /// probe finished drew the CLI providers as unavailable — this republishes the
    /// store so those rows come back with the real answer.
    @Published private(set) var cliGeneration = 0

    /// Providers whose `liveByProvider` entry came from disk at launch rather than
    /// from a fetch this session. They are still fetched on the next picker open;
    /// without this, a seeded entry would read as "already loaded" and never refresh.
    private var seededFromDisk: Set<Provider> = []

    private init() {
        NotificationCenter.default.addObserver(
            forName: .cliAvailabilityResolved, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { ModelCatalogStore.shared.cliGeneration &+= 1 }
        }
        // Notchi's lineup from the last launch, so the Ask menu opens with it
        // instead of the bundled row while the gateway is asked again.
        if let stored = ModelCatalog.persistedNono() {
            adopt(stored, for: .nono, live: false)
            seededFromDisk.insert(.nono)
        }
    }

    /// How many of OpenRouter's usage-ranked free models ride in the picker's unfolded
    /// view. The auto-router sits above them, outside the cap.
    private static let openRouterShortlistLimit = 4

    /// How many rows a keyed provider contributes at rest. Big enough to hold the
    /// curated picks plus a couple of models that landed after the last manifest edit,
    /// small enough that ten configured providers still read as a list rather than a
    /// catalog dump.
    private static let shortlistLimit = 8

    /// Whether `p` can actually serve a request right now. The CLI backends are keyless
    /// (installed + signed in is the test); everyone else needs a stored key.
    static func ready(_ p: Provider) -> Bool {
        switch p {
        case .codex:      return CodexCLIService.isAvailable
        case .claudeCode: return ClaudeCLIService.isAvailable
        case .grokCode:   return GrokCLIService.isAvailable
        case .commandCode: return CommandCodeCLIService.isAvailable
        case .piCode:     return PiCLIService.isAvailable
        case .dshCode:    return DshCLIService.isAvailable
        case .cursorCode: return CursorCLIService.isAvailable
        // The user's own endpoint needs a URL and a model, not necessarily a key.
        case .custom:     return CustomProvider.isConfigured
        default:          return APIKeyStore.current(for: p) != nil
        }
    }

    /// A model pick by the user: the notch's model menu (the Ask chip and ⌘⇧I),
    /// and the `/model` command in Telegram and Signal. With Settings' Model row
    /// (`InlineSettingsView.selectAcrossProviders`), the only ways the main model
    /// changes. Nothing automatic may call this — not the agent, a guide or a retry.
    static func select(provider: Provider, model id: String) {
        if APIKeyStore.selectedProvider != provider {
            APIKeyStore.selectedProvider = provider
        }
        APIKeyStore.saveModel(id, for: provider)
        // An explicit pick counts as "recently used" right away, so the chip's
        // quick menu surfaces it even before the first ask goes out.
        AskModelMRU.record(provider: provider, model: id)
        NotificationCenter.default.post(name: .aiBackendChanged, object: nil)
    }

    /// Kick off the Claude alias→concrete-id probes ("opus" → "claude-opus-5").
    /// Detached and un-awaited: each probe spawns the CLI (seconds), and no picker
    /// should wait on them — consumers fill in reactively when `claudeResolved`
    /// publishes. `refreshResolvedModels` gates itself on the CLI's fingerprint,
    /// so a call that has nothing to learn reads the persisted cache and publishes
    /// instantly. Covers the chat aliases AND the agent picker's ("fable" isn't a
    /// chat alias), so both surfaces get concrete names from one probe run.
    ///
    /// Deliberately *not* gated on `claudeResolved.isEmpty`: Notch is a menu-bar
    /// app that stays up for days, and a once-per-launch probe meant a CLI that
    /// updated underneath it kept showing the previous model until a relaunch.
    /// Re-asking on every picker open is what makes the update land; the real
    /// cost control lives in `refreshResolvedModels`.
    func resolveClaudeAliases(force: Bool = false) {
        guard !claudeResolveInFlight, ClaudeCLIService.isAvailable
        else { return }
        claudeResolveInFlight = true
        var aliases = Provider.claudeCode.availableModels
        for extra in ["fable", "opus", "sonnet"] where !aliases.contains(extra) {
            aliases.append(extra)
        }
        let probeAliases = aliases
        Task { [weak self] in
            let resolved = await Task.detached(priority: .utility) { () -> [String: String] in
                ClaudeCLIService.refreshResolvedModels(aliases: probeAliases, force: force)
                return ClaudeCLIService.resolvedModels
            }.value
            guard let self else { return }
            self.claudeResolveInFlight = false
            if !resolved.isEmpty, resolved != self.claudeResolved { self.claudeResolved = resolved }
        }
    }

    /// Ask the gateway for Notchi's lineup now, past `ModelCatalog`'s hourly
    /// cache. The Ask menu's More models submenu calls this when it opens, so
    /// a model added to the gateway shows up without waiting out the cache.
    func refreshNono() {
        guard !nonoRefreshInFlight, let key = APIKeyStore.current(for: .nono) else { return }
        nonoRefreshInFlight = true
        Task { [weak self] in
            let fresh = await ModelCatalog.fetch(for: .nono, apiKey: key, force: true)
            guard let self else { return }
            self.nonoRefreshInFlight = false
            if let fresh { self.adopt(fresh, for: .nono) }
        }
    }
    private var nonoRefreshInFlight = false

    /// Notchi's lineup through `ModelCatalog`'s hourly cache, asked at launch
    /// once the account has a token. A new install has no lineup on disk, and
    /// without this every surface shows only the bundled Auto row until a model
    /// menu is opened.
    func loadNono() async {
        guard let key = APIKeyStore.current(for: .nono),
              let result = await ModelCatalog.fetch(for: .nono, apiKey: key) else { return }
        adopt(result, for: .nono)
    }

    /// Forget everything cached for `p`, session cache and catalog cache alike, so
    /// the next picker open refetches. Used when a provider's *endpoint* changes
    /// under it — only the custom one can (see `CustomProvider`).
    func forget(_ p: Provider) {
        liveByProvider[p] = nil
        featuredByProvider[p] = nil
        ModelCatalog.invalidate(p)
    }

    /// Cache a freshly fetched list (Settings fetches the current provider on open).
    /// `live: false` is the launch seed from disk, which may be out of date.
    func adopt(_ result: ModelCatalog.Result, for p: Provider, live: Bool = true) {
        guard !result.infos.isEmpty else { return }
        // Settings adopts the cached list again on every open. An unchanged
        // assignment would still publish and re-run the whole settings body.
        if liveByProvider[p] != result.infos { liveByProvider[p] = result.infos }
        if featuredByProvider[p] != result.openRouterFeatured {
            featuredByProvider[p] = result.openRouterFeatured
        }
        if live { seededFromDisk.remove(p) }
        if p == .nono {
            ModelNewMarks.record(result.infos.map { ($0.id, $0.notchiPricing?.addedDate) })
            ModelRatings.nonoNames = Dictionary(result.infos.map { ($0.id, $0.name) },
                                                uniquingKeysWith: { a, _ in a })
            ModelRatings.nonoBlendHosts = Dictionary(result.infos.filter {
                !ModelRatings.isNonoID($0.id)
                    && ModelRatings.isNonoBlend(id: $0.id, pricing: $0.notchiPricing)
            }.map { ($0.id, ModelRatings.nonoHost(id: $0.id, pricing: $0.notchiPricing)) },
                uniquingKeysWith: { a, _ in a })
            // The published list is also the answer to what we should still
            // remember. A model of ours that has been retired is a request the
            // gateway now refuses; left in history it would go on being offered.
            // Only a live list answers that — a stored one can predate a model.
            if live { AskModelMRU.forgetFirstParty(notIn: Set(result.infos.map(\.id))) }
        }
    }

    /// Fetch every keyed provider's live model list once, when a picker opens, so the
    /// rows fill in with real names/metadata. Keyless providers are skipped (they show
    /// their bundled list). Cheap and cancel-safe: results just overwrite the cache, a
    /// provider already cached this session is not re-fetched — nor, thanks to
    /// `ModelCatalog`'s own per-provider+key cache, is one fetched in an earlier session.
    ///
    /// `force` is the manual refresh (Settings' refresh button next to the model chip):
    /// every cache in the chain is bypassed at once — the curated manifest's 6h TTL,
    /// this store's session cache, `ModelCatalog`'s hourly per-(provider, key) cache,
    /// the CLI backends' once-per-launch catalogs and Claude Code's alias probe — so
    /// one tap answers "what does every backend serve *right now*".
    func loadAll(force: Bool = false) async {
        if force {
            // Also the escape hatch for a model wrongly learned as text-only: that
            // set has no TTL of its own, so this button is the only thing that can
            // clear it. See `VisionProbe.forget`.
            VisionProbe.forget()
            await RemoteModelManifest.refreshNow()
        } else {
            await RemoteModelManifest.refreshIfDue()
        }
        // The HTTP catalogs run alongside the CLI probes below, not after them:
        // those spawn codex's app-server, `pi --list-models` and `cursor-agent`
        // one by one, which held Notchi's own list back for seconds.
        let keyed = Task { await loadKeyed(force: force) }
        // Codex is keyless, so the keyed loop below skips it. Fetch its real model list
        // from the app-server off-main and publish it so the picker fills in reactively —
        // even if the launch warm-up hasn't finished yet. Never publish the bare "codex"
        // sentinel (that's the no-models-found fallback).
        if force || liveByProvider[.codex] == nil {
            let ids = await Task.detached(priority: .userInitiated) { () -> [String] in
                CodexCLIService.refreshModels(force: force)
                return CodexCLIService.availableModelIDs
            }.value
            if ids != ["codex"] {
                liveByProvider[.codex] = ids.map { ModelInfo(id: $0, vendor: "OpenAI") }
            }
        }
        // Grok is keyless too — its model ids come from the CLI's own cache file
        // (see `GrokCLIService`), read off-main and published so the picker fills in.
        // Never publish the bare "grok" sentinel (the no-models-found fallback).
        if force || liveByProvider[.grokCode] == nil {
            let ids = await Task.detached(priority: .userInitiated) { () -> [String] in
                GrokCLIService.refreshModels(force: force)
                return GrokCLIService.availableModelIDs
            }.value
            if ids != ["grok"] {
                liveByProvider[.grokCode] = ids.map { ModelInfo(id: $0, vendor: "xAI") }
            }
        }
        // pi is keyless too, and the widest aggregator of the five: its catalog is
        // every provider the user has signed pi into (`pi --list-models`), and each
        // id is `<pi-provider>/<model>` — the model half names the real lab, so the
        // rows carry the right mark rather than one house brand (see
        // `PiCLIService.vendor(forID:)`). Never publish the bare sentinel.
        if force || liveByProvider[.piCode] == nil {
            let ids = await Task.detached(priority: .userInitiated) { () -> [String] in
                PiCLIService.refreshModels(force: force)
                return PiCLIService.availableModelIDs
            }.value
            if ids != [PiCLIService.defaultSentinel] {
                liveByProvider[.piCode] = ids.map {
                    ModelInfo(id: $0, vendor: PiCLIService.vendor(forID: $0),
                              name: PiCLIService.displayName(forID: $0))
                }
            }
        }
        // Cursor is keyless too, and an aggregator like pi: its catalog is whatever
        // the account may run (`cursor-agent --list-models`), and the ids are bare —
        // so the rows carry the catalog's own display names and
        // `CursorCLIService.vendor(forID:)` fills in the labs Cursor's naming drops
        // ("sonnet-4.5" is Anthropic's). Never publish the bare sentinel.
        if force || liveByProvider[.cursorCode] == nil {
            let listed = await Task.detached(priority: .userInitiated) {
                () -> [(id: String, displayName: String)] in
                CursorCLIService.refreshModels(force: force)
                return CursorCLIService.listedModels
            }.value
            if !listed.isEmpty {
                liveByProvider[.cursorCode] = listed.map {
                    ModelInfo(id: $0.id, vendor: CursorCLIService.vendor(forID: $0.id),
                              name: $0.displayName)
                }
            }
        }
        // Command Code's catalog rides its installed CLI build, so nothing in the
        // normal path re-reads it within a launch. A manual refresh re-probes it and
        // republishes the store, since its rows come from `Provider.availableModels`
        // (the static cache) rather than from `liveByProvider`.
        if force {
            await Task.detached(priority: .userInitiated) {
                CommandCodeCLIService.refreshModels(force: true)
            }.value
            cliGeneration &+= 1
        }
        // Claude Code's alias→concrete-id mapping, the CLI twin of the fetches
        // in `loadKeyed` — see `resolveClaudeAliases`.
        resolveClaudeAliases(force: force)
        await keyed.value
    }

    /// The keyed (and custom-endpoint) providers' `/v1/models`, fetched in
    /// parallel. Part of `loadAll`.
    func loadKeyed(force: Bool = false) async {
        await withTaskGroup(of: (Provider, ModelCatalog.Result?).self) { group in
            for p in Provider.offered
            where force || liveByProvider[p] == nil || seededFromDisk.contains(p) {
                // The custom endpoint joins the fetch as soon as it has a URL —
                // its key is optional, so "no key" must not mean "no catalog"
                // (a local Ollama / LM Studio serves `/v1/models` unauthenticated,
                // and that list is the only way to pick one of its models).
                if p == .custom {
                    guard CustomProvider.chatEndpoint != nil else { continue }
                    let key = APIKeyStore.keyOrEmpty(for: p)
                    group.addTask { (p, await ModelCatalog.fetch(for: p, apiKey: key,
                                                                 force: force)) }
                    continue
                }
                guard let key = APIKeyStore.current(for: p) else { continue }
                group.addTask { (p, await ModelCatalog.fetch(for: p, apiKey: key,
                                                             force: force)) }
            }
            for await (p, live) in group {
                if let live { adopt(live, for: p) }
            }
        }
    }

    /// The ids provider `p` contributes to the picker's **collapsed** list — the fold
    /// that keeps a hundred-model catalog from landing as one undifferentiated wall.
    ///
    ///  · **Keyless** providers contribute exactly one row (their default model):
    ///    enough to advertise what a key would unlock, without ten rows you can't call.
    ///  · **OpenRouter** contributes the auto-router plus the top few of its free
    ///    lineup ranked by real usage — millions of users voting with their feet
    ///    (`ModelCatalog` fetches the ranking; `OpenRouterFreeModels.group` cuts it).
    ///  · **Everyone else** contributes their curated shortlist (`availableModels`,
    ///    hot-updated by the remote manifest), intersected with what the live catalog
    ///    actually serves — so an 80-id `/v1/models` dump (embeddings, TTS, whisper…)
    ///    collapses to the handful of chat models we vouch for.
    ///
    /// Everything outside this set still exists in the list, after the shortlist.
    private func shortlistIDs(for p: Provider, infos: [ModelInfo], hasKey: Bool) -> Set<String> {
        guard hasKey else { return Set([infos.first?.id].compactMap { $0 }) }
        if let featured = featuredByProvider[p], !featured.isEmpty {
            let g = OpenRouterFreeModels.group(infos.map(\.id), featured: featured,
                                               limit: Self.openRouterShortlistLimit)
            return Set(g.head + g.featured)
        }
        // The user's own endpoint serves exactly what they chose to host — there's no
        // vendor long tail to cut, and folding a self-hosted model away would leave it
        // unpickable.
        if p == .custom { return Set(infos.map(\.id)) }
        // Nothing live yet: `infos` IS the curated list, so it's already the shortlist.
        guard !infos.isEmpty else { return Set(p.availableModels) }
        let live = Set(infos.map(\.id))
        var keep = Set(p.availableModels.filter(live.contains))
        // Fill the remaining slots with the newest models the vendor serves that the
        // manifest doesn't name. This is the half that maintains itself: a flagship
        // shipped after the last `models.json` edit still shows up, on the vendor's own
        // `created` timestamp, without an app release *or* a manifest deploy. Previews
        // never outrank a stable model — being newest is exactly how an `-exp` build
        // would otherwise take the top slot.
        let fill = infos.filter { !keep.contains($0.id) }
            .enumerated()
            .sorted(by: Self.newerFirst)
            .map(\.element.id)
        keep.formUnion(fill.prefix(max(0, Self.shortlistLimit - keep.count)))
        return keep
    }

    /// **Newest first** — the order every model list in the app is drawn in.
    ///
    /// A vendor's catalog arrives in whatever order its API felt like (roughly
    /// alphabetical for most, insertion order for others): `gpt-5.4-nano` above
    /// `gpt-5.6`, three generations interleaved. The vendor's own `created` timestamp is the one signal that says
    /// which model is the current one, and it keeps working without a manifest edit.
    ///
    /// Two riders on the date: a preview / experimental build never outranks a
    /// shipped model (being newest is exactly how an `-exp` would otherwise take the
    /// top slot), and models the vendor ships no timestamp for fall in behind the
    /// dated ones in the catalog's own order rather than being scattered at random.
    private static func newerFirst(_ a: (offset: Int, element: ModelInfo),
                                   _ b: (offset: Int, element: ModelInfo)) -> Bool {
        let ap = isPrerelease(a.element.id), bp = isPrerelease(b.element.id)
        if ap != bp { return !ap }
        switch (a.element.created, b.element.created) {
        case let (x?, y?) where x != y: return x > y
        case (_?, nil):                 return true
        case (nil, _?):                 return false
        default:                        return a.offset < b.offset
        }
    }

    /// Whether `id` names a preview / experimental build rather than a shipped model.
    /// Matched loosely and on purpose — the cost of misreading one is that it sorts a
    /// few rows lower, not that it disappears.
    private static func isPrerelease(_ id: String) -> Bool {
        let l = id.lowercased()
        return l.contains("preview") || l.contains("-exp") || l.contains("experimental")
            || l.contains("-beta")
    }

    /// A row's title. Claude Code's ids are the CLI's rolling aliases, so a row
    /// would otherwise read "Opus" — a family, not a model; once the probe has
    /// landed it names the concrete model the alias runs ("Claude Opus 5").
    private func title(for info: ModelInfo, provider p: Provider) -> String {
        if info.id.isEmpty { return L("model.picker.default") }
        // Blend's name is written here, not read off the gateway's catalog, so
        // the menu row and the chip beside it say the same thing. A named nono
        // entry keeps the catalog's name, which is the vendor's.
        if p == .nono, ModelRatings.isNonoID(info.id) { return ModelRatings.nonoName(for: info.id) }
        guard p == .claudeCode, let resolved = claudeResolved[info.id]
        else { return info.name }
        return ClaudeCLIService.displayName(forResolved: resolved)
    }

    /// The rows the cross-provider picker shows: every provider's models in one flat
    /// list, ordered as the provider menu is, each tagged with whether it has a usable
    /// key and whether it survives the fold (`featured`). Providers with a key list
    /// their live models (once fetched) or their bundled shortlist; providers without a
    /// key still appear — greyed — so the user sees what a key would unlock and can jump
    /// straight to configuring it. `selected` is the provider in effect: its rows lead.
    func rows(selected: Provider) -> [PickerModel] {
        var rows: [PickerModel] = []
        for p in Provider.offered {
            rows.append(contentsOf: block(for: p))
        }
        return Self.order(rows, selected: selected)
    }

    /// One model's row, exactly as `rows(selected:)` would build it, without
    /// building every other provider's block. The quick menus ask this per row
    /// and per hover; going through `rows(selected:)` there rebuilt and sorted
    /// the whole cross-provider catalog for each one.
    ///
    /// Looked up directly rather than cut from `block(for:)`: that sorts the
    /// provider's whole catalog, hundreds of rows on a gateway, on every hover.
    /// `featured` is the fold's flag and no reader of a single row uses it.
    func row(provider p: Provider, id: String) -> PickerModel? {
        guard Provider.offered.contains(p) else { return nil }
        let info: ModelInfo
        if let live = liveByProvider[p], !live.isEmpty {
            guard let hit = live.first(where: { $0.id == id }) else { return nil }
            info = hit
        } else {
            guard p.availableModels.contains(id) else { return nil }
            info = ModelInfo(id: id, vendor: ModelRatings.vendor(for: id, provider: p))
        }
        return PickerModel(provider: p, providerName: p.displayName, hasKey: Self.ready(p),
                           featured: false, info: info,
                           displayName: title(for: info, provider: p))
    }

    /// One provider's rows in the order the cross-provider picker lists them.
    private func block(for p: Provider) -> [PickerModel] {
        let hasKey = Self.ready(p)
        let infos: [ModelInfo]
        if let live = liveByProvider[p], !live.isEmpty {
            // Free Notchi models switched off in Settings are not offered.
            let hidden = p == .nono ? NotchiModelVisibility.hidden : []
            infos = hidden.isEmpty ? live : live.filter { !hidden.contains($0.id) }
        } else {
            // The provider names the vendor for the ids that don't name their own —
            // Codex's "codex", Claude Code's bare "opus"/"sonnet" aliases — so every
            // row wears its vendor's mark instead of a monogram.
            infos = p.availableModels.map {
                ModelInfo(id: $0, vendor: ModelRatings.vendor(for: $0, provider: p))
            }
        }
        let short = shortlistIDs(for: p, infos: infos, hasKey: hasKey)
        // Shortlisted models lead their provider's block, and **within each half the
        // newest model is first** (`newerFirst`). The vendor's own catalog order is
        // only the last tiebreak.
        let ordered = infos.enumerated().sorted { a, b in
            let af = short.contains(a.element.id), bf = short.contains(b.element.id)
            if af != bf { return af }
            // Notchi Balance lists the Auto entries first.
            if p == .nono {
                let aa = a.element.id.hasPrefix("auto-"), ba = b.element.id.hasPrefix("auto-")
                if aa != ba { return aa }
            }
            return Self.newerFirst(a, b)
        }.map(\.element)
        var block: [PickerModel] = []
        for info in ordered {
            // A model only earns the resting shortlist if its vendor has a real logo —
            // a monogram letter-tile in the featured list reads as ugly/broken, so the
            // long-tail vendors without a bundled mark fold away (still reachable by
            // search, and a selected one always shows regardless).
            let hasLogo = VendorLogos.mark(for: info.vendor) != nil
            block.append(PickerModel(
                provider: p, providerName: p.displayName, hasKey: hasKey,
                featured: short.contains(info.id) && hasLogo, info: info,
                displayName: title(for: info, provider: p)))
        }
        // The logo gate can zero out a whole provider's shortlist — a gateway fronting
        // vendors we ship no mark for, so its first row rides regardless.
        if hasKey, !block.contains(where: \.featured), let first = block.first {
            block[0] = PickerModel(provider: first.provider, providerName: first.providerName,
                                   hasKey: true, featured: true, info: first.info,
                                   displayName: first.displayName)
        }
        return block
    }

    private static func order(_ rows: [PickerModel], selected: Provider) -> [PickerModel] {
        // Ours first, then usable models (the current provider's leading), then
        // greyed ones — the list reads as "the plan you can buy here", then
        // "what you can pick now", then "what a key would unlock".
        //
        // Notchi Balance leads even when it is not the selected provider and
        // even before a key exists, because its rows are the only ones nobody
        // has to arrange anything elsewhere to use. Every other row is a lab or
        // an aggregator the user pays somewhere else; sorting ours in among them
        // by the same rules would file a plan under the vendors it is an
        // alternative to.
        //
        // A stable secondary sort keeps rows from reshuffling as live lists load.
        return rows.enumerated().sorted { a, b in
            let aOurs = a.element.provider.isFirstParty
            let bOurs = b.element.provider.isFirstParty
            if aOurs != bOurs { return aOurs }
            if a.element.hasKey != b.element.hasKey { return a.element.hasKey }
            let aCur = a.element.provider == selected
            let bCur = b.element.provider == selected
            if aCur != bCur { return aCur }
            return a.offset < b.offset
        }.map(\.element)
    }
}

// MARK: - Agent folder recents quick menu

/// The agent compose's "recently worked-in projects" memory — the folder chip's
/// twin of `AskModelMRU`. Fed by every folder that becomes the compose's (a pick,
/// a drop), newest first, persisted in UserDefaults. Folders that have since been
/// moved or deleted are dropped on read rather than offered as dead rows.
enum AgentFolderMRU {
    static let capacity = 6
    private static let defaultsKey = "agent_folder_mru"

    /// Newest first, existing-on-disk only.
    static var entries: [URL] {
        (UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static func record(_ folder: URL) {
        let path = folder.path
        guard !path.isEmpty else { return }
        var list = (UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        list.removeAll { $0 == path }
        list.insert(path, at: 0)
        UserDefaults.standard.set(Array(list.prefix(capacity)), forKey: defaultsKey)
    }
}

/// What the agent compose's folder chip opens: the Ask recents menu's exact card,
/// listing the projects most recently worked in — a click switches the compose to
/// that folder and dismisses. The tail row ("Change folder") is the way out into
/// the real NSOpenPanel, mirroring the model menu's "More models…" door.
struct AgentFolderPickerView: View {
    let folders: [URL]
    let selected: URL?
    let onSelect: (URL) -> Void
    /// Open the full folder panel. The menu closes on its own first.
    let onBrowse: () -> Void
    let onDone: () -> Void

    @State private var current: URL?
    /// A local keyDown monitor is the only reliable way to own the arrow keys inside a
    /// popover — a focused field editor swallows them before SwiftUI sees them.
    @State private var keyMonitor: Any?

    init(folders: [URL], selected: URL?, onSelect: @escaping (URL) -> Void,
         onBrowse: @escaping () -> Void, onDone: @escaping () -> Void) {
        self.folders = folders
        self.selected = selected
        self.onSelect = onSelect
        self.onBrowse = onBrowse
        self.onDone = onDone
        _current = State(initialValue: selected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(folders, id: \.self) { f in
                MenuCardRow(title: f.lastPathComponent, emphasized: true,
                            selected: f == current) {
                    // Menu semantics: one click picks and dismisses. Clicking the
                    // already-armed row just dismisses.
                    if f != current { arm(f) }
                    onDone()
                }
            }
            // The door out of the recents and into the file panel — not a folder
            // to arm, so the ↑/↓ cursor deliberately skips it.
            Rectangle().fill(.white.opacity(0.07))
                .frame(height: 0.5)
                .padding(.horizontal, MenuCard.rowPad)
                .padding(.vertical, 3)
            MenuCardRow(title: L("agent.folder.switch"), selected: false) {
                onDone()
                onBrowse()
            }
        }
        .padding(MenuCard.cardPad)
        .frame(width: cardWidth, alignment: .leading)
        .onAppear(perform: installKeyMonitor)
        .onDisappear(perform: removeKeyMonitor)
    }

    /// Wide enough for the longest folder name, and for the door under them.
    private var cardWidth: CGFloat {
        MenuCard.width(titles: folders.map { ($0.lastPathComponent, nil) }
                        + [(L("agent.folder.switch"), nil)], max: 260)
    }

    private func arm(_ f: URL) {
        current = f
        onSelect(f)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch event.keyCode {
            case 126: step(-1); return nil               // ↑
            case 125: step(1);  return nil               // ↓
            case 36, 76, 53: onDone(); return nil        // Return / keypad Enter / Esc
            default: return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    private func step(_ delta: Int) {
        MenuHoverScope.keyboardMoved()
        guard !folders.isEmpty else { return }
        let cur = current.flatMap { folders.firstIndex(of: $0) } ?? -1
        arm(folders[min(max(cur + delta, 0), folders.count - 1)])
    }
}

// MARK: - Ask recents quick menu

/// The Ask side's "recently used models" memory: the (provider, model) pairs most
/// recently asked through, newest first, capped at ten. Fed by every chat submit
/// (including one-shot regenerate overrides) and by explicit picks, persisted in
/// UserDefaults so the chip menu remembers across launches. This is what the Ask
/// model chip's quick menu lists — the full cross-provider catalog stays in
/// Settings.
enum AskModelMRU {
    struct Entry: Hashable {
        let provider: Provider
        let model: String
    }

    static let capacity = 10
    private static let defaultsKey = "ask_model_mru"

    /// Newest first. Entries whose provider no longer decodes (a removed enum case
    /// after an update) are dropped rather than crashing the menu, and so are
    /// entries for a provider the app no longer offers (`Provider.offered`) — a
    /// recents row is a shortcut back into a backend, so it has to be gated the
    /// same way the menus are. dsh's catalog is fixed in the app, so a dsh entry
    /// outside it (the "dsh" placeholder stored before the catalog existed) is
    /// dropped too.
    static var entries: [Entry] {
        let raw = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        return raw.compactMap { line in
            guard let bar = line.firstIndex(of: "|"),
                  let provider = Provider(rawValue: String(line[..<bar])),
                  Provider.offered.contains(provider)
            else { return nil }
            let model = String(line[line.index(after: bar)...])
            if provider == .dshCode, !DshCLIService.models.contains(model) { return nil }
            return model.isEmpty ? nil : Entry(provider: provider, model: model)
        }
    }

    /// Forget remembered models of ours that the gateway no longer serves —
    /// called when its catalog lands. Other providers' entries are untouched:
    /// only our own lineup is published to us as a complete list.
    static func forgetFirstParty(notIn served: Set<String>) {
        let all = entries
        let kept = all.filter { !$0.provider.isFirstParty || served.contains($0.model) }
        guard kept.count != all.count else { return }
        UserDefaults.standard.set(kept.map { "\($0.provider.rawValue)|\($0.model)" },
                                  forKey: defaultsKey)
    }

    static func record(provider: Provider, model: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = Entry(provider: provider, model: trimmed)
        var list = entries
        list.removeAll { $0 == entry }
        list.insert(entry, at: 0)
        UserDefaults.standard.set(
            list.prefix(capacity).map { "\($0.provider.rawValue)|\($0.model)" },
            forKey: defaultsKey)
    }
}

/// What the Ask model chip opens: the agent quick picker's little glass card, on the
/// chat side. The rows come in captioned sections: Notchi's free models, Notchi's
/// pay-as-you-go models, then the user's own keys and signed-in CLIs. The same
/// model on both sources is two rows, one in each section. With no balance to
/// spend, Notchi rows stay listed but grayed and cannot be picked.
/// A click picks the model AND closes — one gesture, done. ↑/↓ still arm live
/// for keyboard users (Return / Esc close). The armed row is mirrored in local
/// state because a pick commits straight to UserDefaults, which re-renders
/// nothing on its own.
struct AskRecentModelPickerView: View {
    @Environment(\.menuCardLight) private var menuLight
    struct Row: Hashable {
        let provider: Provider
        let id: String
    }

    /// One captioned run of rows. A folded section is one row with a chevron
    /// in place of its caption; its rows open in a submenu beside the card.
    struct Section: Hashable {
        let title: String
        let rows: [Row]
        var folded: Bool = false
        /// A tag after the title: whose models these are ("Notchi").
        var tag: String? = nil
        /// Optional group caption shown once above consecutive folded sections
        /// that share the same group (e.g. "Your own keys" above BYOK providers).
        var group: String? = nil
    }

    /// In display order. Empty sections are not drawn.
    let sections: [Section]
    let onSelect: (Row) -> Void
    let onDone: () -> Void

    @State private var current: Row
    /// The folded section whose submenu is open, by title.
    @State private var openSubmenu: String?
    /// A local keyDown monitor is the only reliable way to own the arrow keys inside a
    /// popover — a focused field editor swallows them before SwiftUI sees them.
    @State private var keyMonitor: Any?
    /// Whether the list is mid-scroll at either edge — the gate for the fades.
    @State private var scrolledOffTop = false
    @State private var scrolledOffBottom = false
    /// The clip view's last reported offset. Held in a reference so storing it
    /// on every scroll tick does not re-render the card; only the two crossings
    /// above are state.
    @State private var scrollOffset = OffsetBox()
    private final class OffsetBox { var value: CGFloat = 0 }
    /// What the search row holds. The card's panel cannot become key, so the
    /// key monitor types into it rather than a text field.
    @State private var query = ""
    /// Each row's searchable text, built once per row, and the last filter
    /// result. A reference, so filling it never re-renders the card.
    @State private var search = SearchCache()
    private final class SearchCache {
        var haystacks: [Row: String] = [:]
        var key: (query: String, sections: [Section])?
        var result: [Section] = []
    }
    /// The quick menu is a custom child panel rather than an `NSMenu`, so the
    /// shared model-detail panel cannot discover its frame from AppKit's menu
    /// windows. This probe retains the SwiftUI card's exact screen rect and lets
    /// each hovered row hang the existing detail card off its right edge.
    @StateObject private var detailAnchor = ModelDetailAnchor()
    /// The list's visible window. A row scrolled out above it still gets
    /// `onHover`: the card's window has a transparent shadow margin over the
    /// chip that opened it, and opening scrolled to the current pick parks the
    /// first rows there, under the pointer. Hover counts only inside this rect.
    @StateObject private var listAnchor = ModelDetailAnchor()
    /// Observed so the first-party rows' wallet note and gray follow the balance.
    @ObservedObject private var nono = NoNoAccount.shared

    init(sections: [Section],
         selectedProvider: Provider, selectedModelID: String,
         onSelect: @escaping (Row) -> Void,
         onDone: @escaping () -> Void) {
        self.sections = sections.filter { !$0.rows.isEmpty }
        self.onSelect = onSelect
        self.onDone = onDone
        _current = State(initialValue: Row(provider: selectedProvider, id: selectedModelID))
    }

    static func isAuto(_ r: Row) -> Bool {
        r.provider.isFirstParty && r.id.hasPrefix("auto-")
    }

    /// The sections as drawn: a folded section is its row alone; its rows
    /// live in the submenu. A query lists every match inline.
    private var shownSections: [Section] {
        if !query.isEmpty {
            return matchedSections.map { Section(title: $0.title, rows: $0.rows) }
        }
        return Self.collapse(sections)
    }

    private static func collapse(_ sections: [Section]) -> [Section] {
        sections.map {
            $0.folded ? Section(title: $0.title, rows: [], folded: true, tag: $0.tag, group: $0.group) : $0
        }
    }

    /// The sections narrowed to the query, empty ones dropped. Memoized on
    /// the query and the rows, so the several reads per render filter once,
    /// and each row's text is built once for the life of the card.
    private var matchedSections: [Section] {
        if query.isEmpty { return sections }
        if let key = search.key, key.query == query, key.sections == sections {
            return search.result
        }
        let terms = ModelSearch.terms(query)
        func matches(_ r: Row) -> Bool {
            let hay: String
            if let cached = search.haystacks[r] {
                hay = cached
            } else {
                hay = ModelSearch.normalized(
                    ModelRatings.prettyName(for: r.id, provider: r.provider)
                    + " " + r.id + " " + r.provider.displayName)
                search.haystacks[r] = hay
            }
            return terms.allSatisfy { hay.contains($0) }
        }
        let result = sections
            .map { Section(title: $0.title, rows: $0.rows.filter(matches), folded: $0.folded, tag: $0.tag, group: $0.group) }
            .filter { !$0.rows.isEmpty }
        search.key = (query, sections)
        search.result = result
        return result
    }

    private var allRows: [Row] { shownSections.flatMap(\.rows) }

    /// The model menus' shared numbers (`MenuCard.picker…`).
    static let fontSize: CGFloat = MenuCard.pickerFontSize
    static let rowPad: CGFloat = MenuCard.pickerRowPad
    static let rowHeight: CGFloat = MenuCard.pickerRowHeight
    private static var rowStride: CGFloat { rowHeight + MenuCard.rowSpacing }
    /// How deep the list dissolves at whichever edge is mid-scroll — two thirds of
    /// a row, enough to see a row go instead of reading as a hard cut.
    private static let edgeFade: CGFloat = 18

    /// What the rows actually add up to, captions and rules included — the
    /// other half of the bottom-edge test (the observer reports the offset, not
    /// the remaining travel).
    private var contentHeight: CGFloat {
        Self.height(shownSections)
    }

    /// Each section is its caption and rows; a folded one is its row. A rule comes before every section after the
    /// first, except between two folded ones.
    private static func height(_ sections: [Section]) -> CGFloat {
        guard !sections.isEmpty else { return rowHeight }
        var h: CGFloat = 0
        var prevGroup: String? = nil
        for section in sections {
            if section.folded {
                if let g = section.group, g != prevGroup {
                    h += captionHeight + MenuCard.rowSpacing
                }
                prevGroup = section.group
                h += rowStride
            } else {
                prevGroup = nil
                h += captionHeight + MenuCard.rowSpacing
                h += CGFloat(section.rows.count) * rowStride
            }
        }
        return h - MenuCard.rowSpacing
    }


    /// A section caption's line: the caption type with 4pt above and 2pt
    /// below, so it sits closer to the rows it names than to the rule above.
    private static let captionHeight: CGFloat =
        ceil(NSFont.systemFont(ofSize: Tokens.TypeSize.caption, weight: .semibold)
            .boundingRectForFont.height) + 6

    /// Rows shown before the list scrolls.
    private static let listRows = 6

    /// Capped at `listRows` plus one caption; a shorter list is as tall as its
    /// rows. Measured from the unfiltered sections, so the card keeps its size
    /// while a query narrows the list.
    private var listHeight: CGFloat {
        min(Self.height(Self.collapse(sections)),
            Self.captionHeight + CGFloat(Self.listRows) * Self.rowStride)
    }

    /// Whether the list outgrows the window and scrolls — the gate for the fades.
    private var overflowing: Bool { contentHeight > listHeight + 0.5 }

    private func updateEdgeFades() {
        let offset = scrollOffset.value
        let top = offset > 0.5
        if top != scrolledOffTop { scrolledOffTop = top }
        let bottom = offset < contentHeight - listHeight - 0.5
        if bottom != scrolledOffBottom { scrolledOffBottom = bottom }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchRow
            ScrollViewReader { proxy in
                NotchScrollView(
                    fade: .custom(start: overflowing && scrolledOffTop,
                                  end: overflowing && scrolledOffBottom,
                                  fade: Self.edgeFade)
                ) {
                    // Lazy: a BYOK catalog is hundreds of rows, and only the
                    // window's ten are on screen.
                    LazyVStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                        let shown = shownSections
                        ForEach(Array(shown.enumerated()), id: \.element.title) { idx, section in
                            if section.folded {
                                if let group = section.group,
                                   idx == 0 || shown[idx - 1].group != group {
                                    caption(group)
                                }
                                foldRow(section)
                            } else {
                                caption(section.title)
                                ForEach(section.rows, id: \.self) { r in
                                    modelRow(r).id(r)
                                }
                            }
                        }
                        if shown.isEmpty { ModelSearchRow.noMatch }
                    }
                    // Zero-size probe on the scroll CONTENT reads the clip view's
                    // offset. Only the two CROSSINGS are stored, never the live
                    // offset: driving a gradient's length from the offset rebuilds
                    // the mask on every tick.
                    .onScrollOffsetChange { offset in
                        scrollOffset.value = offset
                        updateEdgeFades()
                    }
                }
                .frame(height: listHeight)
                .background(ModelDetailAnchorProbe(anchor: listAnchor))
                // Open on the model in effect — it can sit below the fold, and a
                // menu that opens blind to its own selection makes the user hunt.
                .onAppear {
                    guard allRows.contains(current) else { return }
                    proxy.scrollTo(current, anchor: .center)
                }
                // ↑/↓ re-arms live, so follow the armed row.
                .onChange(of: current) { followSelection(proxy) }
                // A new query starts the results from the top.
                .onChange(of: query) {
                    if let first = allRows.first { proxy.scrollTo(first, anchor: .top) }
                }
            }
            if showsNoCreditFooter {
                ModelNoCreditFooter {
                    Self.openAddCredit()
                    onDone()
                }
            }
        }
        .padding(MenuCard.cardPad)
        .frame(width: cardWidth, height: cardHeight, alignment: .topLeading)
        .background(ModelDetailAnchorProbe(anchor: detailAnchor))
        .onAppear {
            if sections.contains(where: { $0.rows.contains { $0.provider.isFirstParty } }) {
                ModelCatalogStore.shared.refreshNono()
            }
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    /// One model row, Notchi or the user's own key — both share the row so the
    /// list reads as one.
    private func modelRow(_ r: Row) -> some View {
        let unavailable = Self.unavailable(r)
        return MenuCardRow(
            title: ModelRatings.prettyName(for: r.id, provider: r.provider),
            accessory: Self.accessory(for: r),
            tag: Self.tag(for: r),
            tagTint: Self.showsNewTag(r) ? Tokens.accent : Tokens.sale,
            brandTitle: Self.isHouse(r),
            dimmed: unavailable,
            fontSize: Self.fontSize,
            height: Self.rowHeight,
            horizontalPadding: Self.rowPad,
            // Settings' glass menus (`GlassMenuCard`): the model in effect
            // carries the wash and the emphasized weight, so every word starts
            // at the same x with no check column.
            emphasized: true,
            selected: r == current,
            haptic: false) {
                guard !unavailable else { return }
                // Menu semantics: one click picks and dismisses.
                if Self.showsNewTag(r) { ModelNewMarks.markSeen(r.id) }
                arm(r)
                onDone()
            }
            .onHover { inside in
                if inside, listAnchor.containsPointer { openSubmenu = nil }
            }
    }

    /// A folded section's row: its title and a right chevron. Hover or a
    /// click opens its rows in a submenu beside the card, the way a native
    /// menu opens one.
    private func foldRow(_ section: Section) -> some View {
        let open = openSubmenu == section.title
        let rows = sections.first { $0.title == section.title }?.rows ?? []
        return MenuCardRow(
            title: section.title,
            notchiMark: section.tag != nil,
            disclosure: false,
            fontSize: Self.fontSize,
            height: Self.rowHeight,
            horizontalPadding: Self.rowPad,
            selected: open,
            pinned: open,
            haptic: false) {
                openSubmenu = open ? nil : section.title
            }
            .onHover { inside in
                guard inside, listAnchor.containsPointer else { return }
                openSubmenu = section.title
            }
            .modifier(MenuCardWindow(
                open: open,
                trailing: true,
                onDismiss: { _ in
                    if openSubmenu == section.title { openSubmenu = nil }
                },
                card: {
                    AnyView(AskModelSubmenuCard(
                        rows: rows,
                        selected: current,
                        hideProviderAccessory: section.group != nil,
                        onPick: { r in
                            if Self.showsNewTag(r) { ModelNewMarks.markSeen(r.id) }
                            arm(r)
                            onDone()
                        },
                        onAddCredit: {
                            Self.openAddCredit()
                            onDone()
                        })
                        .menuCardBackground())
                }))
    }

    /// The search row. Typing goes here from the key monitor while the card is
    /// open; Delete erases, Esc clears it before it closes the card.
    private var searchRow: some View {
        ModelSearchRow(query: query, onClear: { query = "" })
            .padding(.bottom, 6)
    }

    /// A section's name over its rows, inset like the rows' words.
    private func caption(_ title: String) -> some View {
        Text(title)
            .captionLabel()
            .lineLimit(1)
            .padding(.horizontal, Self.rowPad)
            .padding(.top, 4)
            .padding(.bottom, 2)
            .frame(height: Self.captionHeight, alignment: .bottomLeading)
    }

    /// Every row the ↑/↓ cursor can land on: the models that can be picked now.
    private var armable: [Row] {
        allRows.filter { !Self.unavailable($0) }
    }

    /// The row's trailing word. A row on the user's own key or signed-in CLI
    /// names its provider. Ours names today's cap when that is what stops it.
    static func accessory(for r: Row) -> String? {
        guard r.provider.isFirstParty else { return providerLabel(r.provider) }
        guard NoNoAccount.shared.snapshot != nil,
              ModelDetailCard.Wallet.current?.state == .cappedForToday else { return nil }
        return L("nono.dailyCap")
    }

    /// The provider's name, short enough for a row's trailing word.
    static func providerLabel(_ p: Provider) -> String {
        switch p {
        case .dshCode: return "DSH"
        case .codex: return "Codex"
        default: return p.displayName
        }
    }

    /// The house tier — the one row whose name is the product's own wordmark
    /// ("Blend1") rather than a vendor's model id, and the one row drawn in the
    /// brand face.
    static func isHouse(_ r: Row) -> Bool {
        r.provider.isFirstParty && ModelRatings.isNonoID(r.id)
    }

    /// The Notchi models listed first in their section after the recents.
    /// The newly listed models (`ModelNewMarks`), newest first, then GLM.
    static var featuredNotchiIDs: [String] { ModelNewMarks.newIDs + ["glm-5.3-flash"] }

    /// The row's tag: "New" on the featured model, else the percent off on a
    /// paid Notchi model sold below its list price. Free models live under the
    /// "Free models" section and need no per-row "Free" pill.
    static func tag(for r: Row) -> String? {
        if showsNewTag(r) { return L("tag.new") }
        guard r.provider.isFirstParty,
              let pricing = detailModel(for: r).info.notchiPricing,
              !pricing.isFullyDiscounted else { return nil }
        return pricing.discountLabel
    }

    /// The featured Notchi model, inside its seven days and not yet clicked.
    static func showsNewTag(_ r: Row) -> Bool {
        r.provider.isFirstParty && ModelNewMarks.isNew(r.id)
    }

    /// Ours, with nothing left: the row wears `LowBalanceTag`.
    static func lowBalance(_ r: Row) -> Bool {
        r.provider.isFirstParty && NoNoAccount.shared.snapshot != nil
            && !ModelDetailCard.isFree(detailModel(for: r))
            && ModelDetailCard.Wallet.current?.state == .empty
    }

    /// Ours, and the balance cannot pay for a turn — empty or capped for today.
    /// Listed grayed rather than hidden; a click does nothing. A $0 model draws
    /// nothing from the wallet, so it stays available.
    static func unavailable(_ r: Row) -> Bool {
        guard r.provider.isFirstParty, let snapshot = NoNoAccount.shared.snapshot,
              !ModelDetailCard.isFree(detailModel(for: r)) else {
            return false
        }
        return snapshot.isEmpty || snapshot.cappedForToday
    }

    /// A FIXED width, not one measured from the rows — the Agent card's rule
    /// (`AgentModelPickerView.cardWidth`). The BYOK catalogs land while the
    /// card is open, and a width measured from them grew the card under the
    /// pointer and re-measured hundreds of names on every render. A longer
    /// name truncates.
    private var cardWidth: CGFloat { MenuCard.pickerCardWidth }

    private func arm(_ r: Row) {
        current = r
        onSelect(r)
    }

    private func followSelection(_ proxy: ScrollViewProxy) {
        guard allRows.contains(current) else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            proxy.scrollTo(current, anchor: .center)
        }
    }


    /// True when the visible list holds paid Notchi models while the balance
    /// is empty — surfaces the single bottom NO CREDIT + Add footer instead of
    /// tagging every row.
    private var showsNoCreditFooter: Bool {
        allRows.contains(where: Self.lowBalance)
    }

    static func openAddCredit() {
        ModelDetailPanel.shared.hide()
        MenuCardWindow.dismissOpen()
        NotificationCenter.default.post(
            name: .openProviderSettingsRequested,
            object: nil,
            userInfo: ["provider": Provider.nono.rawValue, "addCredit": true]
        )
    }

    /// The card's height: the search row, the list window, and the optional
    /// no-credit footer.
    private var cardHeight: CGFloat {
        var h = listHeight + MenuCard.cardPad * 2
        h += ModelSearchRow.height + 6                      // search capsule + gap
        if showsNoCreditFooter { h += ModelNoCreditFooter.height }
        return h
    }

    /// Reuse the catalog's full metadata whenever the recent row is still present
    /// there. A stale/live-only recent can outlast the catalog snapshot, so keep a
    /// bare-id fallback; it carries the same curated speed/intelligence inference
    /// the full picker uses until richer metadata arrives.
    static func detailModel(for row: Row) -> PickerModel {
        if let model = ModelCatalogStore.shared.row(provider: row.provider, id: row.id) {
            return model
        }
        let name = ModelRatings.prettyName(for: row.id, provider: row.provider)
        let info = ModelInfo(id: row.id,
                             vendor: ModelRatings.vendor(for: row.id, provider: row.provider),
                             name: name)
        return PickerModel(provider: row.provider,
                           providerName: row.provider.displayName,
                           hasKey: ModelCatalogStore.ready(row.provider),
                           featured: false,
                           info: info,
                           displayName: name)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch event.keyCode {
            case 126: step(-1); return nil               // ↑
            case 125: step(1);  return nil               // ↓
            case 36, 76:                                 // Return / keypad Enter
                // A query whose results don't hold the armed row picks the
                // first result.
                if !query.isEmpty, !armable.contains(current), let first = armable.first {
                    arm(first)
                }
                onDone(); return nil
            case 53:                                     // Esc
                if query.isEmpty { onDone() } else { query = "" }
                return nil
            case 51:                                     // Delete
                if event.modifierFlags.contains(.command) {
                    query = ""
                } else if !query.isEmpty {
                    query.removeLast()
                }
                return nil
            case 9 where event.modifierFlags.contains(.command): // ⌘V paste
                if let pasted = NSPasteboard.general.string(forType: .string) {
                    let clean = pasted.replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                    query += clean
                }
                return nil
            default:
                guard let chars = ModelSearch.typed(event) else { return event }
                query += chars
                return nil
            }
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    private func step(_ delta: Int) {
        MenuHoverScope.keyboardMoved()
        let all = armable
        guard !all.isEmpty else { return }
        let cur = all.firstIndex(of: current) ?? -1
        arm(all[min(max(cur + delta, 0), all.count - 1)])
    }
}

/// The submenu a folded section of the Ask model menu opens beside the card:
/// the section's rows, drawn and picked like the card's own.
private struct AskModelSubmenuCard: View {
    typealias Row = AskRecentModelPickerView.Row
    let rows: [Row]
    let selected: Row
    var hideProviderAccessory: Bool = false
    let onPick: (Row) -> Void
    let onAddCredit: () -> Void

    @ObservedObject private var nono = NoNoAccount.shared

    /// Rows shown before the list scrolls.
    private static let listRows = 10
    private static var rowStride: CGFloat {
        AskRecentModelPickerView.rowHeight + MenuCard.rowSpacing
    }

    private var listHeight: CGFloat {
        CGFloat(min(rows.count, Self.listRows)) * Self.rowStride - MenuCard.rowSpacing
    }

    private var contentHeight: CGFloat {
        CGFloat(rows.count) * Self.rowStride - MenuCard.rowSpacing
    }

    private var showsNoCreditFooter: Bool {
        rows.contains(where: AskRecentModelPickerView.lowBalance)
    }

    /// Rows past the tenth sit below the fold. Without the fade the list reads
    /// as complete and those models look missing.
    @State private var scrolledOffTop = false
    @State private var scrolledOffBottom = true

    var body: some View {
        let overflowing = rows.count > Self.listRows
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                NotchScrollView(
                    fade: .custom(start: overflowing && scrolledOffTop,
                                  end: overflowing && scrolledOffBottom,
                                  fade: 18)
                ) {
                    LazyVStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                        ForEach(rows, id: \.self) { r in row(r).id(r) }
                    }
                    .onScrollOffsetChange { offset in
                        let top = offset > 0.5
                        if top != scrolledOffTop { scrolledOffTop = top }
                        let bottom = offset < contentHeight - listHeight - 0.5
                        if bottom != scrolledOffBottom { scrolledOffBottom = bottom }
                    }
                }
                .frame(height: listHeight)
                .onAppear {
                    if rows.contains(selected) { proxy.scrollTo(selected, anchor: .center) }
                }
            }
            if showsNoCreditFooter {
                ModelNoCreditFooter(onAdd: onAddCredit)
            }
        }
        .padding(MenuCard.cardPad)
        .frame(width: MenuCard.pickerCardWidth, alignment: .topLeading)
    }

    private func row(_ r: Row) -> some View {
        typealias V = AskRecentModelPickerView
        let unavailable = V.unavailable(r)
        return MenuCardRow(
            title: ModelRatings.prettyName(for: r.id, provider: r.provider),
            accessory: hideProviderAccessory ? nil : V.accessory(for: r),
            tag: V.tag(for: r),
            tagTint: V.showsNewTag(r) ? Tokens.accent : Tokens.sale,
            brandTitle: V.isHouse(r),
            dimmed: unavailable,
            fontSize: V.fontSize,
            height: V.rowHeight,
            horizontalPadding: V.rowPad,
            emphasized: true,
            selected: r == selected,
            haptic: false) {
                guard !unavailable else { return }
                onPick(r)
            }
    }
}

/// Footer shown under a Notchi model list when the balance is empty: one
/// plain "No credit" line for the whole list and an Add button that jumps to the
/// Balances top-up flow, instead of repeating NO CREDIT on every row.
private struct ModelNoCreditFooter: View {
    let onAdd: () -> Void
    @State private var hovering = false

    /// Divider + vertical rule gaps + row height, for cards sized by arithmetic.
    static var height: CGFloat {
        0.5 + MenuCard.pickerRuleGap * 2 + MenuCard.pickerRowHeight + 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Tokens.ink.opacity(0.08))
                .frame(height: 0.5)
                .padding(.horizontal, MenuCard.pickerRowPad)
                .padding(.vertical, MenuCard.pickerRuleGap)

            HStack(spacing: 6) {
                Text(L("model.detail.nono.empty"))
                    .font(.sf(Tokens.TypeSize.meta))
                    .foregroundStyle(Tokens.text3)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button(action: onAdd) {
                    Text(L("nono.addShort"))
                        .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                        .foregroundStyle(Tokens.text1)
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .frame(height: 20)
                        .prominentSurface(in: Capsule(style: .continuous), lit: hovering)
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(GlassPressStyle())
                .onHover { hovering = $0 }
                .accessibilityLabel(L("nono.add"))
            }
            .padding(.horizontal, MenuCard.pickerRowPad)
            .frame(height: MenuCard.pickerRowHeight + 2)
        }
    }
}

/// The model menus' type-to-filter: matching rules and the key monitor's
/// reading of a keystroke.
enum ModelSearch {
    /// Lowercased letters and digits only, so "glm5" finds "GLM-5.3-Flash".
    static func normalized(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)
            .map(Character.init))
    }

    /// The query's words, normalized. A row matches when its text holds all of them.
    static func terms(_ query: String) -> [String] {
        query.split(separator: " ").map { normalized(String($0)) }.filter { !$0.isEmpty }
    }

    /// The text a keystroke types, or nil for a shortcut, an arrow or a
    /// function key.
    static func typed(_ event: NSEvent) -> String? {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty,
              let chars = event.characters, !chars.isEmpty,
              chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F
                  && !(0xF700...0xF8FF).contains($0.value) })
        else { return nil }
        return chars
    }
}

/// The search row on top of the model menus. Uses the same capsule chrome as
/// Settings' search field (`LiquidGlassFieldChrome` / `.glassCapsule`). The
/// menus' panels cannot become key, so their key monitors type into it.
struct ModelSearchRow: View {
    static let height: CGFloat = 30

    let query: String
    var onClear: (() -> Void)? = nil

    var body: some View {
        let content = HStack(spacing: 6) {
            PhosphorIcon(mark: PhosphorIcons.magnifyingGlass, size: 13)
                .foregroundStyle(Tokens.text3)
            HStack(spacing: 1) {
                if query.isEmpty { Caret(height: MenuCard.pickerFontSize + 2) }
                Text(query.isEmpty ? L("model.picker.search") : query)
                    .font(.sf(MenuCard.pickerFontSize, weight: .regular))
                    .foregroundStyle(query.isEmpty ? Tokens.text4 : Tokens.text1)
                    .lineLimit(1)
                    .truncationMode(.head)
                if !query.isEmpty { Caret(height: MenuCard.pickerFontSize + 2) }
            }
            Spacer(minLength: 0)
        }

        ZStack(alignment: .leading) {
            LiquidGlassFieldChrome(
                hasText: !query.isEmpty,
                isFocused: true,
                invalid: false,
                height: Double(Self.height),
                showClearButton: onClear != nil,
                onClear: { onClear?() }
            )
            content
                .padding(.leading, 10)
                .padding(.trailing, (!query.isEmpty && onClear != nil) ? 35 : 10)
        }
        .frame(height: Self.height)
        .padding(.horizontal, 2)
    }

    /// The text cursor: a 1pt bar blinking at the system field's rate. Its own
    /// view, so only the bar re-renders on each blink.
    private struct Caret: View {
        let height: CGFloat
        @State private var on = true

        var body: some View {
            Rectangle()
                .fill(Tokens.text1)
                .frame(width: 1, height: height)
                .opacity(on ? 1 : 0)
                .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: on)
                .onAppear { on = false }
        }
    }

    /// The "no results" line, in the rows' place.
    static var noMatch: some View {
        Text(L("model.picker.noMatch"))
            .font(.sf(MenuCard.pickerFontSize, weight: .regular))
            .foregroundStyle(Tokens.text4)
            .lineLimit(1)
            .padding(.horizontal, MenuCard.pickerRowPad)
            .frame(height: MenuCard.pickerRowHeight)
    }
}

/// Ordering for Notchi's lineup, and which free models are switched off. The
/// ones the gateway's `/v1/models` marks `offByDefault`, and the bundled pair,
/// go last. A free model can be switched off in Settings → Free models; an
/// `offByDefault` free model starts off. Paid models are always listed.
/// Stored as newline-separated ids so Settings can bind it with `@AppStorage`:
/// a bare id is switched off, a `+id` is an `offByDefault` model switched on.
@MainActor
enum NotchiModelVisibility {
    static let defaultsKey = "notchi_hidden_models"

    static var listedLast: Set<String> {
        let served = ModelCatalogStore.shared.liveByProvider[.nono]?
            .filter { $0.notchiPricing?.offByDefault == true }
            .map(\.id) ?? []
        return bundledListedLast.union(served)
    }

    private static let bundledListedLast: Set<String> = ["mimo-v2.6-flash", "mimo-v2.6-pro"]

    /// Free models the gateway marks `offByDefault`: off until switched on.
    private static var freeOffByDefault: Set<String> {
        Set(ModelCatalogStore.shared.liveByProvider[.nono]?
            .filter { $0.notchiPricing?.offByDefault == true && isFree($0.notchiPricing) }
            .map(\.id) ?? [])
    }

    /// Input and output both $0. A model whose rates have not loaded is not free.
    static func isFree(_ pricing: ModelCatalog.ModelList.Entry.NotchiPricing?) -> Bool {
        guard let pricing else { return false }
        return pricing.inputPerMTok == 0 && pricing.outputPerMTok == 0
            && (pricing.cachedInputPerMTok ?? 0) == 0
    }

    static func hidden(in raw: String) -> Set<String> {
        let lines = raw.split(separator: "\n").map(String.init)
        let switchedOn = Set(lines.filter { $0.hasPrefix("+") }.map { String($0.dropFirst()) })
        return Set(lines.filter { !$0.hasPrefix("+") })
            .union(freeOffByDefault.subtracting(switchedOn))
    }

    static var hidden: Set<String> {
        hidden(in: UserDefaults.standard.string(forKey: defaultsKey) ?? "") // internal-state: per-model menu switches
    }

    /// `raw` with `id` switched on or off.
    static func setting(_ id: String, shown: Bool, in raw: String) -> String {
        let off = freeOffByDefault
        var lines = Set(raw.split(separator: "\n").map(String.init))
        lines.remove(id)
        lines.remove("+" + id)
        if shown, off.contains(id) { lines.insert("+" + id) }
        if !shown, !off.contains(id) { lines.insert(id) }
        return lines.sorted().joined(separator: "\n")
    }

    /// `items` with the `listedLast` models moved to the end, otherwise in
    /// their own order. Switched-off models stay: Settings lists them.
    static func sorted<T>(_ items: [T], id: (T) -> String) -> [T] {
        let last = listedLast
        return items.filter { !last.contains(id($0)) } + items.filter { last.contains(id($0)) }
    }

    /// `items` with the switched-off free models removed and the `listedLast`
    /// models moved to the end, otherwise in their own order.
    static func ordered<T>(_ items: [T], id: (T) -> String) -> [T] {
        let last = listedLast
        let hidden = hidden
        let shown = items.filter { !hidden.contains(id($0)) }
        return shown.filter { !last.contains(id($0)) } + shown.filter { last.contains(id($0)) }
    }
}

/// A stable reference to the custom quick menu's SwiftUI root. Its screen frame
/// is read at hover time, so the detail card follows a menu that moved with the
/// island without publishing geometry on every layout pass.
@MainActor
private final class ModelDetailAnchor: ObservableObject {
    weak var view: NSView?

    var frame: NSRect? {
        guard let view, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    /// Whether the pointer is inside this view right now.
    var containsPointer: Bool { frame?.contains(NSEvent.mouseLocation) == true }
}

private struct ModelDetailAnchorProbe: NSViewRepresentable {
    let anchor: ModelDetailAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityElement(false)
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

// MARK: - Agent model recents

/// The agent side's "recently run models" memory — `AskModelMRU`'s twin, and what
/// the quick picker's top section lists. Fed by every explicit pick and by every
/// launched run, newest first, persisted in UserDefaults.
///
/// Stored as ONE cross-engine list but read per engine: the picker only ever
/// shows the armed engine's fleet, and a per-engine cap that lived in the store
/// would let a busy engine's picks evict a quiet one's history entirely.
///
/// A nil model — the engine's own CLI-config default — is a real choice here
/// (it's what Codex runs before its model list lands), so it rides as an empty
/// id rather than being dropped on the way in.
enum AgentModelMRU {
    struct Entry: Hashable {
        let engine: AgentEngine
        /// nil = the engine's CLI-config default.
        let model: String?
    }

    /// How much history the store keeps, across every engine. Comfortably more
    /// than the picker shows per engine (`AgentModelPickerView.recentRows`), so
    /// switching engines back and forth doesn't erode either one's list.
    static let capacity = 24
    private static let defaultsKey = "agent_model_mru"

    /// Newest first. Entries whose engine no longer decodes (a removed case
    /// after an update) are dropped rather than crashing the picker.
    static var entries: [Entry] {
        let raw = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        return raw.compactMap { line in
            guard let bar = line.firstIndex(of: "|"),
                  let engine = AgentEngine(rawValue: String(line[..<bar]))
            else { return nil }
            let model = String(line[line.index(after: bar)...])
            return Entry(engine: engine, model: model.isEmpty ? nil : model)
        }
    }

    /// One engine's history, newest first.
    static func entries(for engine: AgentEngine) -> [Entry] {
        entries.filter { $0.engine == engine }
    }

    static func record(engine: AgentEngine, model: String?) {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = Entry(engine: engine, model: (trimmed?.isEmpty ?? true) ? nil : trimmed)
        var list = entries
        list.removeAll { $0 == entry }
        list.insert(entry, at: 0)
        UserDefaults.standard.set(
            list.prefix(capacity).map { "\($0.engine.rawValue)|\($0.model ?? "")" },
            forKey: defaultsKey)
    }
}

// MARK: - Agent quick picker (⌘⇧I)

/// An agent engine's brand mark, tinted like the surrounding text — Codex's bundled
/// template asset, Claude's the Anthropic sunburst already bundled for the model
/// picker. Shared by the compose chip's row and the ⌘⇧I quick picker.
struct AgentEngineMark: View {
    let engine: AgentEngine
    let size: CGFloat
    let tint: Color

    var body: some View {
        switch engine {
        case .codex:
            Image("CodexMark")
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .foregroundStyle(tint)
        case .claude:
            if let mark = VendorLogos.mark(for: "Anthropic") {
                SVGPathShape(pathData: mark.path, viewBox: mark.viewBox)
                    .fill(tint, style: FillStyle(eoFill: true))
                    .frame(width: size, height: size)
            }
        case .grok:
            if let mark = VendorLogos.mark(for: "xAI") {
                SVGPathShape(pathData: mark.path, viewBox: mark.viewBox)
                    .fill(tint, style: FillStyle(eoFill: true))
                    .frame(width: size, height: size)
            }
        case .commandCode:
            if let mark = VendorLogos.mark(for: "Command Code") {
                SVGPathShape(pathData: mark.path, viewBox: mark.viewBox)
                    .fill(tint, style: FillStyle(eoFill: true))
                    .frame(width: size, height: size)
            }
        case .cursor:
            if let mark = VendorLogos.mark(for: "Cursor") {
                SVGPathShape(pathData: mark.path, viewBox: mark.viewBox)
                    .fill(tint, style: FillStyle(eoFill: true))
                    .frame(width: size, height: size)
            }
        case .pi:
            if let mark = VendorLogos.mark(for: "PI") {
                SVGPathShape(pathData: mark.path, viewBox: mark.viewBox)
                    .fill(tint, style: FillStyle(eoFill: true))
                    .frame(width: size, height: size)
            }
        case .dsh:
            if let mark = VendorLogos.mark(for: "DeepSeek") {
                SVGPathShape(pathData: mark.path, viewBox: mark.viewBox)
                    .fill(tint, style: FillStyle(eoFill: true))
                    .frame(width: size, height: size)
            }
        }
    }
}

/// The agent's two dials — model and reasoning effort — as one card, and what ⌘⇧I
/// summons anywhere in the panel. It's the compose chip's NSMenu without the menu: the
/// whole model list across engines is on screen at once, with the effort ladder for the
/// current pick right under it, so raising Opus to `xhigh` is one chord and two keys
/// instead of a menu, a submenu, and a hunt.
///
/// **Everything applies live.** The cursor *is* the selection: ↑/↓ arms the model it
/// lands on, ←/→ steps the effort. Nothing here is destructive — these are the picks
/// the *next* run will use — so a card that committed only on Return would just be a
/// second thing to remember. Return and Esc both simply close it. A mouse click on a
/// model row picks it and closes in one gesture (plain menu semantics); only the
/// effort slider and the engine switch keep the card open, since those are dials
/// you adjust, not a choice you make once.
struct AgentModelPickerView: View {
    @Environment(\.menuCardLight) private var menuLight
    /// Every available engine's model choices, flattened in menu order — picking a
    /// model picks its engine with it, exactly as the chip's menu does.
    let choices: [AgentModelChoice]
    let selectedEngine: AgentEngine
    let selectedModelID: String?
    let selectedEffort: AgentEffort?
    let onSelectModel: (AgentModelChoice) -> Void
    /// nil = clear back to the CLI's own default effort.
    let onSelectEffort: (AgentEffort?) -> Void
    let onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A local keyDown monitor is the only reliable way to own the arrow keys inside a
    /// popover — a focused field editor swallows them before SwiftUI sees them.
    @ObservedObject private var hoverScope = MenuHoverScope.shared
    @State private var keyMonitor: Any?
    /// The live mirror the key monitor's captured closure reads (`choices` is a `let`
    /// captured at install time, and Codex's model list can land after the card opens).
    @State private var choicesMirror: [AgentModelChoice] = []
    @State private var effortsMirror: [AgentEffort] = []
    /// Bumped when a CLI answers a question the card asked while drawing — today
    /// that's Command Code's effort probe (`AgentEffortCatalog`), which spawns on
    /// the first look at a model and lands about a second later. Mutating it
    /// re-evaluates `efforts`, so the rungs fill in under the pointer instead of
    /// waiting for the next open. Never read: the invalidation IS the effect.
    @State private var probeGeneration = 0
    /// True only when the selection just moved via ↑/↓, so the list scrolls to keep it
    /// visible. A click never sets it — the clicked row is visible by definition, and
    /// scrolling the list under the pointer is exactly the misbehavior a hover-driven
    /// list has to avoid.
    @State private var scrollToSelection = false
    /// Hover on the engine row — its wash, matching a model row's.
    @State private var engineHovering = false
    /// Which edge of the list is mid-scroll, and so has something to dissolve.
    /// Bools rather than the live offset — see the observer in `body`.
    @State private var scrolledOffTop = false
    @State private var scrolledOffBottom = false
    /// The Agent picker is also a custom child panel, so give the shared detail
    /// window the same exact screen anchor the Ask recents menu supplies.
    @StateObject private var detailAnchor = ModelDetailAnchor()
    /// The list's visible window — see the Ask recents menu's `listAnchor`.
    @StateObject private var listAnchor = ModelDetailAnchor()
    /// The armed row's wash is one shared shape that *slides* between rows
    /// instead of blinking off one row and on another — the springy glide is the
    /// card's one piece of motion. It lives as a single offset-driven shape
    /// BEHIND the row stack (see `body`), not as a per-row
    /// `matchedGeometryEffect` background: one persistent shape whose offset is
    /// plain row arithmetic can't desync from the rows, and the rows themselves
    /// keep constant view structure.

    /// The spring every selection change rides — the wash glide, the label
    /// weight shift, and the effort bars all share it so the card moves as one.
    private static let selectionSpring = Animation.spring(response: 0.28, dampingFraction: 0.85)

    /// The engines on offer, in the order their choices were handed in — what the
    /// bottom bar's switch shows.
    private var engines: [AgentEngine] {
        var out: [AgentEngine] = []
        for c in choices where !out.contains(c.engine) { out.append(c.engine) }
        return out
    }

    /// The card's content width — a FIXED constant, deliberately not derived
    /// from the armed engine's rows. Deriving it meant the card resized on every
    /// engine flip (a short fleet shrank it, a long id grew it) and the rows
    /// slid out from under the pointer mid-switch. So width is pinned
    /// to the narrow end: names longer than it truncate (`MenuCardRow` is
    /// `lineLimit(1)` + tail), which is the right trade for a card that hangs
    /// off the notch and carries two- or three-token model names.
    private var cardWidth: CGFloat { Self.fixedWidth }

    /// The one width every engine draws at. It fits the
    /// engine caption ("Command Code") and the model names that exist; anything
    /// past it was only ever a vendor id spending width it hadn't earned. Shared
    /// with the Ask menu, which caps itself here.
    private static let fixedWidth: CGFloat = MenuCard.pickerWidth

    /// The armed engine's whole fleet. The other engine's sits behind its mark in
    /// the bottom bar, so the rows can stay bare names.
    private var allEngineChoices: [AgentModelChoice] {
        choices.filter { $0.engine == selectedEngine }
    }

    /// The models this engine was most recently run with, newest first, capped at
    /// `recentRows` — the list's top half. An aggregator's catalog is twenty-odd
    /// ids of which any one user touches three or four, so the vendor's own order
    /// buries the models you actually use behind ones you never will. Entries the
    /// engine no longer offers are dropped rather than shown as dead rows.
    private var recentChoices: [AgentModelChoice] {
        let fleet = allEngineChoices
        var out: [AgentModelChoice] = []
        for entry in AgentModelMRU.entries(for: selectedEngine) {
            guard out.count < Self.recentRows,
                  let hit = fleet.first(where: { $0.id == entry.model }),
                  !out.contains(hit)
            else { continue }
            out.append(hit)
        }
        return out
    }

    /// Everything the recents don't already carry, in the engine's own order —
    /// the list's bottom half. Nothing is hidden here, and nothing is listed
    /// twice: this is the SAME fleet, just with the used few lifted out of it.
    private var otherChoices: [AgentModelChoice] {
        let recent = Set(recentChoices)
        return allEngineChoices.filter { !recent.contains($0) }
    }

    /// What the search row holds — see the Ask menu's `query`.
    @State private var query = ""

    /// Both halves narrowed to the query, read once per render.
    private var shown: (recent: [AgentModelChoice], other: [AgentModelChoice]) {
        let recent = recentChoices, other = otherChoices
        let terms = ModelSearch.terms(query)
        guard !terms.isEmpty else { return (recent, other) }
        func matches(_ c: AgentModelChoice) -> Bool {
            let hay = ModelSearch.normalized(c.label + " " + (c.id ?? "") + " "
                                             + groupTitle(for: c.engine))
            return terms.allSatisfy { hay.contains($0) }
        }
        return (recent.filter(matches), other.filter(matches))
    }

    /// The list's content, in the order it's drawn: recents, then the rest.
    /// Everything downstream — ↑/↓, the gliding wash's row arithmetic, the
    /// overflow fades — reads this one flat array, so the split is a rule about
    /// ORDER, not a second list to keep in sync.
    private var engineChoices: [AgentModelChoice] {
        let s = shown
        return s.recent + s.other
    }

    /// How many rows the recents section holds. Twice the list's own
    /// four-row window, so the section is worth scrolling into but can never
    /// become the whole list on a big catalog.
    private static let recentRows = 8

    /// Whether the two halves both exist and so want a rule between them. A
    /// first-ever open (no history) and an engine whose whole fleet is already
    /// recent both draw one plain list.
    private var showsDivider: Bool {
        let s = shown
        return !s.recent.isEmpty && !s.other.isEmpty
    }

    /// What was last armed per engine while this card is up, so flipping
    /// GPT → Claude → GPT lands back on the GPT model you had, not on the
    /// list's first row.
    @State private var lastPick: [AgentEngine: AgentModelChoice] = [:]

    /// What the group caption says — the family name, not the CLI's ("GPT", not
    /// "Codex": the rows under it are GPT models, and that's the word the user knows).
    private func groupTitle(for e: AgentEngine) -> String {
        switch e {
        case .codex:  return "GPT"
        case .claude: return "Claude"
        case .grok:   return "Grok"
        // No family to name — the rows under it are Claude, GPT, Qwen, Kimi …, so
        // the caption is the account they all run through.
        case .commandCode: return "Command Code"
        // Same again: Cursor's rows are Codex, Claude, Gemini and its own
        // Composer, so the caption is the account they run through.
        case .cursor: return "Cursor"
        // Same, one level out: pi's rows span several accounts as well as several
        // labs, so the caption is the CLI itself.
        case .pi:     return "PI"
        case .dsh:    return "DSH"
        }
    }

    /// The row title inside a group: the caption already names the family, so
    /// "GPT-5.6-Terra" shortens to "5.6-Terra" and "Claude Fable" to "Fable".
    /// Labels without the family prefix (Codex's bare "Codex" default) pass through.
    /// Grok is exempt: its models are bare version numbers, and a row reading
    /// just "4.5" says nothing — "Grok 4.5" stays whole.
    private func shortLabel(_ c: AgentModelChoice) -> String {
        // Grok's models are bare version numbers ("4.5" alone says nothing), and
        // Command Code's, pi's and Cursor's span a dozen families the caption
        // can't stand in for — all of them keep their labels whole.
        if c.engine == .grok || c.engine == .commandCode || c.engine == .pi
            || c.engine == .cursor {
            return c.label
        }
        let family = groupTitle(for: c.engine).lowercased()
        for sep in ["-", " "] {
            let p = family + sep
            if c.label.lowercased().hasPrefix(p), c.label.count > p.count {
                return String(c.label.dropFirst(p.count))
            }
        }
        return c.label
    }

    /// The effort ladder for the model in effect — Codex's rungs differ per model, so
    /// this re-reads on every pick.
    private var efforts: [AgentEffort] {
        selectedEngine.effortChoices(forModelID: selectedModelID)
    }

    private func isSelected(_ c: AgentModelChoice) -> Bool {
        c.engine == selectedEngine && c.id == selectedModelID
    }

    /// The list window is AT MOST four rows: the fleet's own height while it is
    /// shorter, four rows and a scroll once it is longer — the same rule the Ask
    /// recents card uses. Not four rows flat: that would sit a single-model fleet
    /// on rows of air, and the card changes height on a flip anyway (the effort
    /// ladder is drawn only for models that have rungs). What keeps a flip from
    /// throwing the rows around is the anchor — the card hangs from its top edge,
    /// so the list stays where it is and only the ladder and the engine row below
    /// it move.
    private static let listRows = MenuCard.pickerListRows
    /// How deep the list dissolves at whichever edge is actually mid-scroll —
    /// two thirds of a row, enough to see a row go instead of a hard cut.
    private static let edgeFade: CGFloat = 18

    /// The window the rows are drawn in: the four-row cap, or the content when it
    /// is shorter. Measured from the unfiltered fleet, so the card keeps its
    /// size while a query narrows the list.
    ///
    /// Rows are a fixed height at fixed spacing, so the height is pure arithmetic —
    /// DEMANDED explicitly rather than `.frame(maxHeight:)`, because a flexible
    /// ScrollView inside an NSPopover just accepts whatever height the popover
    /// last proposed and clips.
    private var listHeight: CGFloat {
        let recent = recentChoices.count, all = allEngineChoices.count
        let full = CGFloat(max(1, all)) * MenuCard.pickerRowStride - MenuCard.rowSpacing
            + (recent > 0 && recent < all ? Self.dividerStride : 0)
        return min(windowHeight, full)
    }

    /// The cap — four rows, whatever the fleet's length.
    private var windowHeight: CGFloat {
        CGFloat(Self.listRows) * MenuCard.pickerRowStride - MenuCard.rowSpacing
    }

    /// What the rows actually add up to — the list's height while it is short, and
    /// the other half of the bottom-edge test (the observer reports the offset,
    /// not the remaining travel). Floored at one row so an engine whose fleet has
    /// not landed yet leaves a row of space rather than a negative frame.
    private var contentHeight: CGFloat {
        CGFloat(max(1, engineChoices.count)) * MenuCard.pickerRowStride - MenuCard.rowSpacing
            + (showsDivider ? Self.dividerStride : 0)
    }

    /// Whether the list actually outgrows the window and scrolls — the gate for
    /// the edge fades below.
    private var overflowing: Bool { engineChoices.count > Self.listRows }

    var body: some View {
        // Model, then effort, then engine: the card reads top-down from the
        // choice you came to make to the dials that qualify it. The model list
        // leads because it's what the card is for; the engine sits last because
        // it's the rarest change and it re-fills everything above it.
        let rows = shown
        VStack(alignment: .leading, spacing: 0) {
            ModelSearchRow(query: query, onClear: { query = "" })
                .padding(.bottom, 4)
            hairline
            ScrollViewReader { proxy in
                NotchScrollView(
                    fade: .custom(start: scrolledOffTop,
                                  end: scrolledOffBottom,
                                  fade: Self.edgeFade)
                ) {
                    VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                        // Only the armed engine's models — the other engine is one
                        // tap away in the engine switch below, so the rows stay
                        // bare names. The ones this engine actually gets run with
                        // lead; the rest of its catalog follows under a rule.
                        ForEach(rows.recent, id: \.self, content: modelRow)
                        if !rows.recent.isEmpty && !rows.other.isEmpty { listDivider }
                        ForEach(rows.other, id: \.self, content: modelRow)
                        if rows.recent.isEmpty && rows.other.isEmpty, !query.isEmpty {
                            ModelSearchRow.noMatch
                        }
                    }
                    // The armed wash: ONE persistent shape behind the row stack,
                    // riding a row-index offset (rows are a fixed height and spacing,
                    // so the position is pure arithmetic). Re-arming animates the
                    // offset — the springy glide between rows — with no
                    // matchedGeometryEffect and no per-row background insertion,
                    // so the wash can never disagree with the rows' geometry.
                    .background(alignment: .topLeading) {
                        if hoverScope.hovered == nil, let i = engineChoices.firstIndex(where: isSelected) {
                            MenuHighlight()
                                .frame(height: MenuCard.pickerRowHeight)
                                .frame(maxWidth: .infinity)
                                .offset(y: washOffset(row: i))
                                .animation(Self.selectionSpring, value: i)
                        }
                    }
                    // No runway. A card this small can't spend two thirds of a row
                    // on empty space at each end just to give a taper something to
                    // dissolve into — reserved at rest, it reads as the list hung
                    // too low under the card's top edge. The fades are gated on
                    // real scroll position instead (see `scrolledOffTop`), so at
                    // rest the first row sits where every other menu's first row
                    // does, and the taper only exists while rows are leaving.
                    // Zero-size probe on the scroll CONTENT reads the clip view's
                    // offset. Only the two CROSSINGS are stored, never the live
                    // offset: driving a gradient's length from the offset rebuilds
                    // the mask on every tick, which is what made the settings pane
                    // crawl (see `paneScrolledOffTop`). These flip once each.
                    .onScrollOffsetChange { offset in
                        let top = offset > 0.5
                        if top != scrolledOffTop { scrolledOffTop = top }
                        let bottom = offset < contentHeight - listHeight - 0.5
                        if bottom != scrolledOffBottom { scrolledOffBottom = bottom }
                    }
                }
                .frame(height: listHeight)
                .background(ModelDetailAnchorProbe(anchor: listAnchor))
                // The height is the one thing here that must NOT animate. A flip
                // to a shorter fleet resizes the card's window in the same pass,
                // and that resize is a snap — a list easing down to its new height
                // inside an already-shrunk window is just a clipped card for the
                // length of the ease. Model picks ride `selectionSpring`, so
                // without this the frame would be swept into it.
                .animation(nil, value: listHeight)
                // Open centered on the current pick — with the fleet of models the
                // armed one can sit below the fold, and a picker that opens blind to
                // its own selection makes the user hunt for their bearings.
                .onAppear {
                    if let c = engineChoices.first(where: isSelected) {
                        // Seed the per-engine memory so switching away and back
                        // restores what was armed when the card opened.
                        lastPick[c.engine] = c
                        proxy.scrollTo(c, anchor: .center)
                    }
                }
                // ↑/↓ re-arms live, so follow the selection — but only for keyboard
                // moves (see `scrollToSelection`).
                .onChange(of: selectedModelID) { followSelection(proxy) }
                .onChange(of: selectedEngine) { followSelection(proxy) }
                // A new query starts the results from the top.
                .onChange(of: query) {
                    syncMirrors()
                    if let first = engineChoices.first { proxy.scrollTo(first, anchor: .top) }
                }
            }

            // Thinking strength — the same native detent slider the settings
            // pane's hover-sensitivity row uses: one tick per rung, the
            // leftmost detent = the CLI's own default, a label under every
            // detent. ←/→ still step the effort.
            //
            // Dropped whole for a model with no rungs, rather than shown as a
            // one-detent dial that does nothing. Over half of Command Code's
            // fleet has no adjustable reasoning effort at all (the CLI says so
            // in as many words), and a dead slider claims a choice that isn't
            // there. Its hairlines go with it — a section that isn't drawn
            // shouldn't leave its rules behind.
            if !efforts.isEmpty {
                hairline
                effortBar
                    // Caption, slider and marks share the model rows' left edge —
                    // the card has ONE text column, not one per section.
                    .padding(.horizontal, MenuCard.pickerRowPad)
            }

            hairline

            // The engine — the single switch that chooses whose fleet the list
            // above shows. A full-width row in the list's own language (bare
            // word, hover wash, no border), because it IS a row of this card,
            // not a control parked in a bar.
            engineRow
        }
        // Content width first, padding outside — sized bottom-up from what the
        // content actually needs (see `cardWidth`), never a top-down frame the
        // children can overflow. The popover canvas, the system's content
        // placement, and the `presentationBackground` slab are all negotiated
        // from this size; a child spilling past it is what desynced the three.
        .frame(width: cardWidth)
        .padding(MenuCard.cardPad)
        .background(ModelDetailAnchorProbe(anchor: detailAnchor))
        .onAppear {
            syncMirrors()
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: choices) { syncMirrors() }
        .onChange(of: efforts) { syncMirrors() }
        .onChange(of: selectedEngine) { syncMirrors() }
        .onReceive(NotificationCenter.default.publisher(for: .cliAvailabilityResolved)) { _ in
            probeGeneration &+= 1
        }
    }

    /// One model row. The shared menu row, minus its own wash: the armed
    /// highlight here is the single gliding shape behind the stack.
    @ViewBuilder
    private func modelRow(_ c: AgentModelChoice) -> some View {
        MenuCardRow(title: shortLabel(c),
                    fontSize: MenuCard.pickerFontSize,
                    height: MenuCard.pickerRowHeight,
                    horizontalPadding: MenuCard.pickerRowPad,
                    emphasized: true,
                    selected: isSelected(c), wash: false, haptic: false) {
            // Menu semantics, same as the Ask recents menu: one click picks the
            // model AND closes — no lingering card after the choice is made. The
            // effort dial below is what keeps the card open.
            if !isSelected(c) { arm(c) }
            onDone()
        }
        .id(c)
    }

    /// Project an Agent CLI choice into the catalog model the shared detail card
    /// already understands. Concrete catalog metadata wins; a just-landed CLI
    /// model still gets the same curated fallback until that catalog catches up.
    private func detailModel(for choice: AgentModelChoice) -> PickerModel? {
        guard let id = choice.id else { return nil }
        let provider: Provider
        switch choice.engine {
        case .codex:       provider = .codex
        case .claude:      provider = .claudeCode
        case .grok:        provider = .grokCode
        case .cursor:      provider = .cursorCode
        case .commandCode: provider = .commandCode
        case .pi:          provider = .piCode
        case .dsh:         provider = .dshCode
        }
        if let model = ModelCatalogStore.shared.row(provider: provider, id: id) {
            return model
        }
        let info = ModelInfo(id: id,
                             vendor: ModelRatings.vendor(for: id, provider: provider),
                             name: choice.label)
        return PickerModel(provider: provider,
                           providerName: provider.displayName,
                           hasKey: ModelCatalogStore.ready(provider),
                           featured: false,
                           info: info,
                           displayName: choice.label)
    }

    /// The rule between the used few and the rest of the catalog, at the Ask
    /// menu's rule gap.
    private var listDivider: some View {
        Rectangle().fill(.white.opacity(0.07))
            .frame(height: 0.5)
            .padding(.horizontal, MenuCard.pickerRowPad)
            .padding(.vertical, MenuCard.pickerRuleGap)
    }

    /// What the divider costs every row under it: its own height plus the extra
    /// stack spacing its insertion adds. The wash rides pure row arithmetic (it
    /// never measures the rows), so the one thing that isn't a row has to be
    /// counted by hand here and in `contentHeight`.
    private static let dividerStride: CGFloat = 0.5 + MenuCard.pickerRuleGap * 2 + MenuCard.rowSpacing

    /// Where the armed wash sits: its row's offset, plus the divider once the
    /// armed row is below it.
    private func washOffset(row i: Int) -> CGFloat {
        CGFloat(i) * MenuCard.pickerRowStride
            + (showsDivider && i >= shown.recent.count ? Self.dividerStride : 0)
    }

    /// The rule between the card's three sections — inset to the rows' own
    /// text column so it reads as a fold in the list, not a bar across the card.
    private var hairline: some View {
        Rectangle().fill(.white.opacity(0.07)).frame(height: 0.5)
            .padding(.horizontal, MenuCard.pickerRowPad)
            .padding(.vertical, MenuCard.pickerRuleGap)
    }

    /// The engine switch: a plain full-width row carrying the family name, and a
    /// chevron that surfaces with the hover wash. Borderless on purpose — a chip
    /// here would be the only outlined thing on the card.
    private var engineRow: some View {
        let shape = Capsule(style: .continuous)
        return Menu {
            ForEach(engines, id: \.self) { e in
                Button { switchEngine(e) } label: {
                    if e == selectedEngine {
                        Label(groupTitle(for: e), systemImage: "checkmark")
                    } else {
                        Text(groupTitle(for: e))
                    }
                }
            }
        } label: {
            // At rest it's just the word, in the quietest ink on the card — the
            // engine is the thing you change least here, so it reads as a
            // footnote naming whose models these are. The chevron is the part
            // that says "this is a control", and it only has to say that once
            // the pointer is here, so it fades in with the wash. Spelled out
            // whole, which a full row has the width for ("Command Code").
            HStack(spacing: 6) {
                Text(groupTitle(for: selectedEngine))
                    .font(.sf(MenuCard.pickerFontSize, weight: .regular))
                    .foregroundStyle(engineHovering ? Tokens.text2 : Tokens.text4)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(icon: "chevron.up.chevron.down")
                    .font(.sf(Tokens.TypeSize.badge, weight: .semibold))
                    .foregroundStyle(Tokens.text3)
                    .opacity(engineHovering ? 1 : 0)
            }
            .padding(.horizontal, MenuCard.pickerRowPad)
            .frame(height: MenuCard.pickerRowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { if engineHovering { MenuHighlight() } }
            .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { engineHovering = $0 }
        .animation(.easeOut(duration: Tokens.rowFade), value: engineHovering)
    }

    /// The thinking-strength dial: one line naming the dial AND where it stands
    /// ("Effort High"), then the native detent slider. Not a label per rung, and
    /// not even the two ends — the thumb's position already carries the range,
    /// so words at both margins were furniture. This says the one thing the
    /// thumb can't: which rung it's sitting on.
    private var effortBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(L("agent.effort"))
                // Only the rung word changes, so only it animates — and it
                // SUBSTITUTES rather than edits, so a cross-fade in place read as
                // one word smearing through another. `blurReplace` is the native
                // transition for exactly that: the outgoing word defocuses and
                // shrinks away while the incoming one resolves out of blur.
                //
                // It's a transition, not a `contentTransition`, so it needs a
                // real insertion/removal — hence the `.id`, which makes each rung
                // its own view. The ZStack holds them in one place while they
                // overlap (a plain swap would let the HStack reflow mid-flight),
                // and `fixedSize` keeps each word typeset at its ideal width so
                // neither re-wraps on the way through.
                ZStack(alignment: .leading) {
                    Text(effortLabel(for: currentEffortIndex))
                        .fixedSize()
                        .id(currentEffortIndex)
                        .transition(.blurReplace)
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.3),
                           value: currentEffortIndex)
            }
            .font(.sf(Tokens.TypeSize.meta, weight: .regular))
            .foregroundStyle(Tokens.text3)
            .lineLimit(1)
            NativeDetentSlider(value: effortPosition, ticks: positionCount)
                .frame(height: 20)
        }
    }

    /// The detent ladder's position count — rungs plus the CLI default's empty
    /// leftmost detent.
    private var positionCount: Int { efforts.count + 1 }

    /// Position 0 = default (nil); position i (1…count) = rungs[i-1].
    private var currentEffortIndex: Int {
        guard let selectedEffort, let i = efforts.firstIndex(of: selectedEffort) else { return 0 }
        return i + 1
    }

    /// The slider's position binding. Writes snap to the nearest detent and
    /// fire only on a real change, so a drag doesn't spam `onSelectEffort`
    /// with the same rung every frame.
    private var effortPosition: Binding<Double> {
        Binding(
            get: { Double(currentEffortIndex) },
            set: { position in
                let idx = min(max(Int(position.rounded()), 0), positionCount - 1)
                guard idx != currentEffortIndex else { return }
                onSelectEffort(idx == 0 ? nil : efforts[idx - 1])
            }
        )
    }

    private func effortLabel(for index: Int) -> String {
        index == 0 ? L("agent.effort.default") : L("agent.effort.\(efforts[index - 1].rawValue)")
    }

    private func syncMirrors() {
        choicesMirror = engineChoices
        effortsMirror = efforts
    }

    /// Arm a model and remember it as its engine's pick, so the bottom bar's
    /// switch can restore it later.
    private func arm(_ c: AgentModelChoice) {
        lastPick[c.engine] = c
        onSelectModel(c)
    }

    /// Flip the list to another engine, re-arming what was last picked there (or
    /// its first model). The armed row may sit below the fold of the freshly
    /// swapped list, so this scrolls to it like a keyboard step does.
    private func switchEngine(_ e: AgentEngine) {
        guard e != selectedEngine,
              let pick = lastPick[e] ?? choices.first(where: { $0.engine == e })
        else { return }
        scrollToSelection = true
        withAnimation(Self.selectionSpring) { arm(pick) }
    }

    /// Scroll the armed row into view after a keyboard step. Reads and clears the
    /// `scrollToSelection` flag so click-driven selection changes never move the list.
    private func followSelection(_ proxy: ScrollViewProxy) {
        guard scrollToSelection else { return }
        scrollToSelection = false
        guard let c = choicesMirror.first(where: isSelected) else { return }
        withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(c, anchor: .center) }
    }

    // MARK: Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch event.keyCode {
            case 126: stepModel(-1); return nil          // ↑
            case 125: stepModel(1);  return nil          // ↓
            case 123: stepEffort(-1); return nil         // ←
            case 124: stepEffort(1);  return nil         // →
            case 36, 76:                                 // Return / keypad Enter
                // A query whose results don't hold the armed model picks the
                // first result.
                let rows = choicesMirror
                if !query.isEmpty, !rows.contains(where: isSelected), let first = rows.first {
                    arm(first)
                }
                onDone(); return nil
            case 53:                                     // Esc
                if query.isEmpty { onDone() } else { query = "" }
                return nil
            case 51:                                     // Delete
                if event.modifierFlags.contains(.command) {
                    query = ""
                } else if !query.isEmpty {
                    query.removeLast()
                }
                return nil
            case 9 where event.modifierFlags.contains(.command): // ⌘V paste
                if let pasted = NSPasteboard.general.string(forType: .string) {
                    let clean = pasted.replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                    query += clean
                }
                return nil
            default:
                guard let chars = ModelSearch.typed(event) else { return event }
                query += chars
                return nil
            }
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    /// Arm the model ±1 along the flat list, clamping at the ends, and flag the move
    /// so the list scrolls to keep the armed row visible.
    private func stepModel(_ delta: Int) {
        MenuHoverScope.keyboardMoved()
        let rows = choicesMirror
        guard !rows.isEmpty else { return }
        let cur = rows.firstIndex(where: isSelected) ?? -1
        let next = min(max(cur + delta, 0), rows.count - 1)
        scrollToSelection = true
        withAnimation(Self.selectionSpring) { arm(rows[next]) }
    }

    /// Step the effort ±1 along the ladder. Index -1 is the CLI default (nothing lit),
    /// so ← off the first rung lands back there.
    private func stepEffort(_ delta: Int) {
        let rungs = effortsMirror
        guard !rungs.isEmpty else { return }
        let cur = selectedEffort.flatMap { rungs.firstIndex(of: $0) } ?? -1
        let next = min(max(cur + delta, -1), rungs.count - 1)
        onSelectEffort(next < 0 ? nil : rungs[next])
    }
}

/// The "New" tag on Notchi models in the Ask model menu. A model gets it for
/// seven days from the date the gateway says it went on sale (`addedAt`),
/// and loses it once its row is clicked. A model the gateway sends no date for
/// counts from the first time this install sees it; the first lineup an
/// install records is the baseline, and nothing in it is new that way.
enum ModelNewMarks {
    private static let firstSeenKey = "modelNewMarks.firstSeen"
    private static let seenKey = "modelNewMarks.seen"
    private static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    // Read once, written through. Rows ask on every render.
    private static var firstSeen: [String: Double] =
        UserDefaults.standard.dictionary(forKey: firstSeenKey) as? [String: Double] ?? [:] {
        didSet { UserDefaults.standard.set(firstSeen, forKey: firstSeenKey) }
    }

    private static var seen: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? []) {
        didSet { UserDefaults.standard.set(Array(seen), forKey: seenKey) }
    }

    /// The gateway's dates, from the last lineup. Not stored: the lineup is.
    private static var addedAt: [String: Date] = [:]

    /// Note the ids in a lineup. Ids already noted keep their first-seen date.
    static func record(_ lineup: [(id: String, added: Date?)]) {
        addedAt = Dictionary(lineup.compactMap { e in e.added.map { (e.id, $0) } },
                             uniquingKeysWith: { a, _ in a })
        let ids = lineup.map(\.id)
        guard !ids.isEmpty else { return }
        var dates = firstSeen
        let baseline = dates.isEmpty
        let now = Date().timeIntervalSince1970
        var changed = false
        for id in ids where dates[id] == nil {
            dates[id] = baseline ? 0 : now
            changed = true
        }
        if baseline { migrateLegacyMark(into: &dates) }
        if changed { firstSeen = dates }
    }

    /// 0.9.32 and earlier tagged one model by hand. Its tag keeps the rest of
    /// its seven days.
    private static func migrateLegacyMark(into dates: inout [String: Double]) {
        let id = "claude-haiku-5.5"
        let d = UserDefaults.standard
        guard dates[id] != nil,
              !d.bool(forKey: "modelNewMark.\(id).seen"),
              let first = d.object(forKey: "modelNewMark.\(id).firstShown") as? Date
        else { return }
        dates[id] = first.timeIntervalSince1970
    }

    /// When the seven days start for `id`: the gateway's date, else the first
    /// sighting after the baseline.
    private static func start(_ id: String) -> Date? {
        if let date = addedAt[id] { return date }
        guard let first = firstSeen[id], first > 0 else { return nil }
        return Date(timeIntervalSince1970: first)
    }

    static func isNew(_ id: String) -> Bool {
        guard !seen.contains(id), let start = start(id) else { return false }
        return Date().timeIntervalSince(start) < lifetime
    }

    /// The ids tagged right now, newest first.
    static var newIDs: [String] {
        Set(Array(addedAt.keys) + Array(firstSeen.keys)).filter(isNew)
            .sorted { (start($0) ?? .distantPast) > (start($1) ?? .distantPast) }
    }

    static func markSeen(_ id: String) {
        var s = seen
        if s.insert(id).inserted { seen = s }
    }
}
