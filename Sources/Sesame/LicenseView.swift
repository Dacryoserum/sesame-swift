#if canImport(SwiftUI)
import SwiftUI

/// State and actions behind ``LicenseView``. Use it directly to build your own window.
@MainActor
public final class LicenseModel: ObservableObject {
    @Published public private(set) var status: Status?
    @Published public var key = ""
    @Published public private(set) var busy = false
    /// What went wrong, written for the user (the API's `fix` when there is one).
    @Published public private(set) var message: String?

    public let sesame: Sesame

    public init(sesame: Sesame) { self.sesame = sesame }

    public var license: License? {
        switch status {
        case .licensed(let l), .trial(_, let l): l
        default: nil
        }
    }

    public func refresh() async {
        status = await sesame.status()
    }

    public func activate() async {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        await run { _ = try await self.sesame.activate(key: k) }
        if message == nil { key = "" }
    }

    public func startTrial() async {
        await run { _ = try await self.sesame.startTrial() }
    }

    public func deactivate() async {
        await run { try await self.sesame.deactivate() }
    }

    private func run(_ action: @escaping () async throws -> Void) async {
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await action()
        } catch {
            message = Self.describe(error)
        }
        await refresh()
    }

    static func describe(_ error: Error) -> String {
        switch error as? SesameError {
        case .api(_, _, let detail, let fix): fix ?? detail ?? "The license server refused the request."
        case .network: "No connection to the license server. Check your internet connection and try again."
        case .testLicenseInRelease: "Test licenses only work in development builds."
        case .noFingerprint: "This Mac could not be identified."
        case .invalidToken: "The license server answered with an invalid license."
        case .noLicense, .none: error.localizedDescription
        }
    }

    static func describe(_ reason: UnlicensedReason) -> String {
        switch reason {
        case .noLicense: "Enter your license key to unlock the app."
        case .expired: "Your license has expired."
        case .revoked: "This license has been revoked."
        case .suspended: "This license is suspended."
        case .machineDeactivated: "This Mac was deactivated. Activate it again with your key."
        case .offlineTooLong: "Connect to the internet to check your license."
        case .clockTampered: "Your Mac's date and time look wrong. Fix them to use the app."
        case .testLicenseInRelease: "Test licenses only work in development builds."
        case .invalidToken: "Your license could not be verified. Enter your key again."
        case .noFingerprint: "This Mac could not be identified."
        }
    }
}

/// Ready-made license window: enter a key, buy, start a trial, deactivate this Mac.
///
/// ```swift
/// LicenseView(sesame: sesame, buyURL: URL(string: "https://api.sesamekeys.dev/pay/…")!, offersTrial: true)
/// ```
///
/// Every string can be replaced with ``Texts``; the layout follows the system (it fits a sheet or a
/// Settings tab). For a fully custom design, use ``LicenseModel``.
public struct LicenseView: View {
    public struct Texts: Sendable {
        public var title = "License"
        public var keyPlaceholder = "XXXX-XXXX-XXXX-XXXX-XXXX"
        public var activate = "Activate"
        public var buy = "Buy a License"
        public var startTrial = "Start Free Trial"
        public var deactivate = "Deactivate This Mac"
        public var licensedTo = "Licensed"
        public var trialDaysLeft: @Sendable (Int) -> String = { $0 == 1 ? "1 day left in your trial" : "\($0) days left in your trial" }
        public var paymentIssue = "Your last payment failed: update your card to keep your license."
        public init() {}
    }

    @StateObject private var model: LicenseModel
    let buyURL: URL?
    let offersTrial: Bool
    let texts: Texts
    let onChange: (@MainActor (Status) -> Void)?
    @Environment(\.openURL) private var openURL

    /// - Parameter onChange: called with the new status after an activation, trial or
    ///   deactivation (to unlock or lock the rest of the app).
    public init(
        sesame: Sesame,
        buyURL: URL? = nil,
        offersTrial: Bool = false,
        texts: Texts = Texts(),
        onChange: (@MainActor (Status) -> Void)? = nil
    ) {
        _model = StateObject(wrappedValue: LicenseModel(sesame: sesame))
        self.buyURL = buyURL
        self.offersTrial = offersTrial
        self.texts = texts
        self.onChange = onChange
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(texts.title).font(.title2.weight(.semibold))
            switch model.status {
            case .none:
                ProgressView().frame(maxWidth: .infinity)
            case .licensed(let lic):
                licensed(lic, trialDays: nil)
            case .trial(let days, let lic):
                licensed(lic, trialDays: days)
                keyEntry
            case .unlicensed(let reason):
                Text(LicenseModel.describe(reason)).foregroundStyle(.secondary)
                keyEntry
            }
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Error: \(message)")
            }
        }
        .padding(20)
        .frame(minWidth: 360, alignment: .leading)
        .disabled(model.busy)
        .task { await model.refresh() }
        .onChange(of: model.status) { status in
            if let status { onChange?(status) }
        }
    }

    @ViewBuilder private func licensed(_ lic: License, trialDays: Int?) -> some View {
        if let days = trialDays {
            Label(texts.trialDaysLeft(days), systemImage: "clock")
        } else {
            Label(texts.licensedTo, systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            if lic.paymentIssue { Text(texts.paymentIssue).font(.callout).foregroundStyle(.orange) }
            Button(texts.deactivate) { Task { await model.deactivate() } }
        }
    }

    private var keyEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField(texts.keyPlaceholder, text: $model.key)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { Task { await model.activate() } }
                    .accessibilityLabel("License key")
                Button(texts.activate) { Task { await model.activate() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                if let buyURL { Button(texts.buy) { openURL(buyURL) } }
                if offersTrial, model.license == nil {
                    Button(texts.startTrial) { Task { await model.startTrial() } }
                }
            }
        }
    }
}
#endif
