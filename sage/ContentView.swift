//
//  ContentView.swift
//  sage
//
//  Menu bar popover: subscriptions first, API-key cycle/usage below.
//

import SwiftUI
import Combine // Timer.publish(...).autoconnect() lives here

struct ContentView: View {
    let store: SageStore
    @State private var showingAddForm = false
    @State private var newProvider: ApiProvider = .openai
    @State private var draftKeys = ProviderKeys()
    @State private var addError: String?
    @State private var isSaving = false
    private let timer = Timer.publish(every: 15 * 60, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.configuredProviders.isEmpty && store.detectedSubscriptions.isEmpty {
                emptyState
            } else {
                if !store.detectedSubscriptions.isEmpty {
                    sectionHeader("Subscriptions")
                    ForEach(store.detectedSubscriptions) { source in
                        subscriptionRow(source)
                    }
                }
                if !store.configuredProviders.isEmpty {
                    if !store.detectedSubscriptions.isEmpty { Divider() }
                    sectionHeader("API keys")
                    ForEach(store.configuredProviders) { provider in
                        providerRow(provider)
                    }
                    cycleFooter
                }
            }
            if showingAddForm {
                Divider()
                addForm
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 384)
        .onAppear {
            Task { await store.refresh() }
        }
        .onReceive(timer) { _ in
            Task { await store.refresh() }
        }
    }

    // MARK: - Sections

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private var cachedTag: some View {
        Text("· cached")
            .font(.caption2)
            .foregroundStyle(.orange)
    }

    private func brandColor(_ provider: ApiProvider) -> Color {
        switch provider {
        case .openai: .green
        case .anthropic: .orange
        case .gemini: .blue
        case .kimi: .indigo
        }
    }

    private func brandColor(_ source: SubscriptionSource) -> Color {
        switch source {
        case .claude: .orange
        case .codex: .green
        case .antigravity: .cyan
        case .geminiCli: .blue
        case .kimiCode: .indigo
        case .cursor: .primary
        }
    }

    private func leftColor(_ left: Double) -> Color {
        if left <= 10 { return .red }
        if left <= 35 { return .orange }
        return .green
    }

    private var cycleFooter: some View {
        let cycle = store.cycle
        return Text("cycle: day \(cycle.dayOfCycle)/\(cycle.daysInCycle) · resets \(cycle.endDateString) (\(cycle.daysLeft)d left)")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.top, 2)
    }

    private func providerRow(_ provider: ApiProvider) -> some View {
        let status = store.statuses[provider]
        let quotas = (status?.error == nil || status?.stale == true) ? Array((status?.quotas ?? []).prefix(4)) : []
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(brandColor(provider)).frame(width: 7, height: 7)
                Text(provider.label)
                    .font(.subheadline.weight(.medium))
                if store.isStale(provider) {
                    cachedTag
                }
                Spacer(minLength: 0)
                if store.canRemove(provider) {
                    Button {
                        store.removeProvider(provider)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove \(provider.label)")
                    .accessibilityLabel("Remove \(provider.label)")
                }
            }
            Text(store.usageText(for: provider))
                .font(.caption)
                .foregroundStyle(store.hasError(provider) ? .orange : .secondary)
            if let warning = store.usageWarning(for: provider) {
                Text(warning)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !quotas.isEmpty {
                ForEach(Array(quotas.enumerated()), id: \.offset) { _, window in
                    rateWindowRow(window)
                }
            }
        }
        .contextMenu {
            if store.canRemove(provider) {
                Button("Remove \(provider.label)", role: .destructive) {
                    store.removeProvider(provider)
                }
            }
        }
    }

    private func subscriptionRow(_ source: SubscriptionSource) -> some View {
        let status = store.subscriptionStatuses[source]
        let windows = status?.windows ?? []
        let hasCachedData = status?.stale == true && status?.ok == true && (!windows.isEmpty || status?.credits != nil)
        let quotaWindows = windows.filter { $0.category == nil }
        let modelLimits = windows.filter { $0.category == .model }
        let rateLimits = windows.filter { $0.category == .rate }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(brandColor(source)).frame(width: 7, height: 7)
                Text(source.label)
                    .font(.subheadline.weight(.medium))
                if let plan = status?.plan {
                    Text(plan)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if hasCachedData {
                    cachedTag
                }
            }
            if let error = status?.error, !hasCachedData {
                // Auth/session errors hide stale numbers so recovery instructions win.
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !windows.isEmpty || status?.credits != nil {
                ForEach(Array(quotaWindows.enumerated()), id: \.offset) { _, window in
                    windowRow(window)
                }
                if !modelLimits.isEmpty {
                    Text("Model limits")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(modelLimits.enumerated()), id: \.offset) { _, window in
                        windowRow(window)
                    }
                }
                if !rateLimits.isEmpty {
                    Text("Rate limits")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(rateLimits.enumerated()), id: \.offset) { _, window in
                        rateWindowRow(window)
                    }
                }
                if let credits = status?.credits {
                    creditsRow(credits)
                }
                if hasCachedData, let error = status?.error {
                    Text("refresh failed: \(error)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            } else {
                Text("no data yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func creditsRow(_ credits: CreditsInfo) -> some View {
        if let balance = credits.balance, !balance.isEmpty {
            HStack(spacing: 8) {
                Text("Credits")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 104, alignment: .leading)
                Text("$\(balance)")
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
        if let used = credits.used, !used.isEmpty {
            let cap = credits.limit.flatMap { $0.isEmpty ? nil : "/$\($0)" } ?? ""
            HStack(spacing: 8) {
                Text("Extra usage")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 104, alignment: .leading)
                Text("$\(used)\(cap)")
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
    }

    @ViewBuilder
    private func windowRow(_ window: UsageWindow) -> some View {
        if let used = window.usedPercent {
            let left = max(0, 100 - used)
            let label = window.label.replacingOccurrences(of: "(all models)", with: "").trimmingCharacters(in: .whitespaces)
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 104, alignment: .leading)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                usageBar(used: used, color: leftColor(left))
                Text("\(Int(left.rounded()))% left")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(leftColor(left))
                    .frame(width: 52, alignment: .trailing)
                Text(formatResetDuration(window.resetsAt) ?? "")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 60, alignment: .trailing)
                    .lineLimit(1)
            }
        } else {
            rateWindowRow(window)
        }
    }

    private func rateWindowRow(_ window: UsageWindow) -> some View {
        let remaining = window.remaining.map { formatLimitNumber($0) }
        let limit = window.limit.map { formatLimitNumber($0) }
        let unit = window.unit ?? "requests"
        let value: String = if let remaining, let limit {
            "\(remaining)/\(limit) \(unit)"
        } else if let remaining {
            "\(remaining) \(unit)"
        } else if let limit {
            "\(limit) \(unit)"
        } else if let used = window.usedPercent {
            "\(Int(max(0, (100 - used).rounded())))% left"
        } else {
            "—"
        }
        return HStack(spacing: 8) {
            Text(window.label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 104, alignment: .leading)
                .lineLimit(1)
            Text(value)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(formatResetDuration(window.resetsAt) ?? "")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .trailing)
                .lineLimit(1)
        }
    }

    private func formatLimitNumber(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    private func usageBar(used: Double, color: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                if used > 0 {
                    Capsule().fill(color)
                        .frame(width: geo.size.width * min(1, max(0.02, used / 100)))
                }
            }
        }
        .frame(height: 6)
        .accessibilityLabel("usage")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Nothing to show yet.")
                .font(.subheadline)
            Text("Add an API key with the + button, or sign in to Claude Desktop, Claude Code, Codex, Antigravity (`sage hook install antigravity`), Gemini CLI, Kimi Code, or Cursor — subscriptions appear automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Add-key form

    private func binding(_ keyPath: WritableKeyPath<ProviderKeys, String?>) -> Binding<String> {
        Binding(
            get: { draftKeys[keyPath: keyPath] ?? "" },
            set: { draftKeys[keyPath: keyPath] = $0 })
    }

    private var adcBinding: Binding<Bool> {
        Binding(
            get: { draftKeys.useAdc == true },
            set: { draftKeys.useAdc = $0 ? true : nil })
    }

    private var canSaveProvider: Bool {
        !isSaving && draftKeys.canSave(for: newProvider)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Provider", selection: $newProvider) {
                ForEach(ApiProvider.allCases) { provider in
                    Text(provider.label).tag(provider)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: newProvider) { _, _ in
                draftKeys = ProviderKeys()
                addError = nil
            }

            if newProvider.usesGcpFields {
                SecureField("API key (optional if using GCP)", text: binding(\.apiKey))
                    .textFieldStyle(.roundedBorder)
                TextField("GCP project ID (optional, Cloud Monitoring)", text: binding(\.projectId))
                    .textFieldStyle(.roundedBorder)
                TextField("BigQuery billing table project.dataset.table", text: binding(\.billingTable))
                    .textFieldStyle(.roundedBorder)
                TextField("Service account JSON path (optional)", text: binding(\.serviceAccountPath))
                    .textFieldStyle(.roundedBorder)
                Toggle("Use gcloud ADC", isOn: adcBinding)
                    .font(.caption)
            } else {
                SecureField(
                    newProvider.supportsAdminKey ? "API key (optional if using admin key)" : "API key",
                    text: binding(\.apiKey))
                    .textFieldStyle(.roundedBorder)
                if newProvider.supportsAdminKey {
                    SecureField("Admin key (optional, enables spend)", text: binding(\.adminKey))
                        .textFieldStyle(.roundedBorder)
                }
            }

            if let addError {
                Text(addError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button(isSaving ? "Validating…" : "Save") {
                    isSaving = true
                    addError = nil
                    let keysToSave = draftKeys.scoped(for: newProvider)
                    Task {
                        let error = await store.addProvider(newProvider, keys: keysToSave)
                        isSaving = false
                        if let error {
                            addError = "saved, but validation failed: \(error)"
                        } else {
                            showingAddForm = false
                            draftKeys = ProviderKeys()
                        }
                    }
                }
                .disabled(!canSaveProvider)
                Button("Cancel") {
                    showingAddForm = false
                    addError = nil
                }
            }
            .font(.caption)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 16) {
            HoverIconButton(systemName: "arrow.clockwise", help: "Refresh now", title: "Refresh now", disabled: store.isRefreshing) {
                Task { await store.refresh(force: true) }
            }

            HoverIconButton(systemName: showingAddForm ? "minus" : "plus", help: "Add API key") {
                showingAddForm.toggle()
                addError = nil
            }

            Spacer()

            HoverMenuButton {
                Button("Open ~/.sage folder") {
                    NSWorkspace.shared.open(SageStore.directory)
                }
                Divider()
                Button("Quit sage") {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .font(.system(size: 14, weight: .medium))
    }
}

#Preview {
    ContentView(store: SageStore())
}

// MARK: - Footer buttons with hover feedback

struct HoverIconButton: View {
    let systemName: String
    let help: String
    var title: String? = nil
    var disabled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if let title {
                    Label(title, systemImage: systemName)
                        .padding(.horizontal, 6)
                } else {
                    Image(systemName: systemName)
                        .frame(width: 24, height: 24)
                }
            }
            .frame(minHeight: 24)
            .background(hovering && !disabled ? Color.primary.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? .tertiary : .primary)
        .disabled(disabled)
        // Icon buttons in a menu bar popover should never show AppKit's key
        // focus ring — the popover otherwise auto-focuses the first enabled
        // one (the + button) on open.
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct HoverMenuButton<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var hovering = false

    var body: some View {
        Menu {
            content()
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 24, height: 24)
                .background(hovering ? Color.primary.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .focusEffectDisabled()
        .onHover { hovering = $0 }
    }
}
