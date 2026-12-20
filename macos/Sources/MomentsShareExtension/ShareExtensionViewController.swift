// high-risk: sharing: iOS Share Extension entry point staging 1-9 images into the App Group inbox
import Foundation
import MomentsCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ShareExtensionViewController: UIViewController {
    private let viewModel = ShareExtensionViewModel()
    private var loadTask: Task<Void, Never>?

    deinit {
        loadTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(Paper.canvas)
        let root = ShareExtensionView(
            viewModel: viewModel,
            onCancel: { [weak self] in
                self?.loadTask?.cancel()
                self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
            },
            onRetry: { [weak self] in
                guard let self, self.viewModel.canRetry else { return }
                self.loadTask = Task { [weak self] in await self?.viewModel.retry() }
            },
            onSubmit: { [weak self] partial in self?.submitAndFinish(partial: partial) }
        )
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host); view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        viewModel.loadContext(from: Self.liveQueue())
        let providers = Self.imageProviders(from: extensionContext)
        loadTask = Task { [weak self] in
            await self?.viewModel.loadImages(from: providers)
        }
    }

    private func submitAndFinish(partial: Bool) {
        guard let queue = Self.liveQueue() else {
            viewModel.errorKey = "Could not save to Moments. Open Moments and try again."; return
        }
        Task { @MainActor [weak self] in
            guard let self, self.viewModel.stageToInbox(using: queue, partial: partial) else { return }
            PaperAnnouncement.post(String(localized: "Saved to Moments", table: "Recent"))
            try? await Task.sleep(for: .seconds(ShareExtensionQueue.confirmationDurationSeconds))
            self.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// Resolves the live App Group queue only when `MomentsAppGroupIdentifier`
    /// is explicitly configured (non-empty, non-unexpanded) and not in a test
    /// process, so unsigned/CI/`.dev` builds degrade cleanly to `nil`.
    static func liveQueue(
        infoPlistValue: String? = Bundle.main.object(forInfoDictionaryKey: ShareExtensionAppGroup.infoPlistKey) as? String,
        isTestProcess: Bool = TestDataIsolationGuard.isTestProcess,
        containerURLProvider: (String) -> URL? = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    ) -> ShareExtensionQueue? {
        guard !isTestProcess,
              let groupID = ShareExtensionAppGroup.configuredIdentifier(infoPlistValue: infoPlistValue),
              let container = containerURLProvider(groupID) else {
            return nil
        }
        return ShareExtensionQueue(rootURL: container.appendingPathComponent(ShareExtensionQueue.inboxFolderName, isDirectory: true))
    }

    private static func imageProviders(from context: NSExtensionContext?) -> [NSItemProvider] {
        ((context?.inputItems as? [NSExtensionItem]) ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
    }
}
