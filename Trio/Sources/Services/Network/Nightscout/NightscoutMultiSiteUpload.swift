import Foundation

struct NightscoutUploadTarget: Equatable {
    let label: String
    let url: URL
    let apiSecret: String
    let isEnabled: Bool

    // Fixed secondary Nightscout destination with toggle hardcoded ON
    static let glurooSecondary = NightscoutUploadTarget(
        label: "Gluroo Secondary",
        url: URL(string: "https://bde0.ns.gluroo.com/")!,
        apiSecret: "bde03248-d464-4853-ac4c-6f77079ca052",
        isEnabled: true
    )

    static func makeUploadTargets(
        primaryURL: URL?,
        primarySecret: String
    ) -> [NightscoutUploadTarget] {
        var targets: [NightscoutUploadTarget] = []

        if let primaryURL {
            targets.append(
                NightscoutUploadTarget(
                    label: "Primary",
                    url: primaryURL,
                    apiSecret: primarySecret,
                    isEnabled: true
                )
            )
        }

        targets.append(.glurooSecondary)
        return targets
    }
}

enum NightscoutUploadError: Error {
    case noEnabledTargets
    case partialFailure([(target: NightscoutUploadTarget, error: Error)])
}

actor NightscoutFanoutUploader {
    private let sendPayload: @Sendable (NightscoutUploadTarget, Data) async throws -> Void

    init(
        sendPayload: @escaping @Sendable (NightscoutUploadTarget, Data) async throws -> Void
    ) {
        self.sendPayload = sendPayload
    }

    func upload(payload: Data, to targets: [NightscoutUploadTarget]) async throws {
        let enabledTargets = targets.filter(\.isEnabled)
        guard !enabledTargets.isEmpty else {
            throw NightscoutUploadError.noEnabledTargets
        }

        var failures: [(target: NightscoutUploadTarget, error: Error)] = []

        await withTaskGroup(of: (NightscoutUploadTarget, Error?).self) { group in
            for target in enabledTargets {
                group.addTask { [sendPayload] in
                    do {
                        try await sendPayload(target, payload)
                        return (target, nil)
                    } catch {
                        return (target, error)
                    }
                }
            }

            for await (target, error) in group {
                if let error {
                    failures.append((target, error))
                }
            }
        }

        if !failures.isEmpty {
            throw NightscoutUploadError.partialFailure(failures)
        }
    }

    func uploadEncodable<Payload: Encodable>(
        _ payload: Payload,
        label: String,
        targets: [NightscoutUploadTarget],
        encoder: JSONEncoder = JSONEncoder()
    ) async {
        do {
            let encoded = try encoder.encode(payload)
            try await upload(payload: encoded, to: targets)
        } catch NightscoutUploadError.partialFailure(let failures) {
            for failure in failures {
                print("Nightscout \(label) upload failed for \(failure.target.label) (\(failure.target.url)): \(failure.error)")
            }
        } catch {
            print("Nightscout \(label) upload error: \(error)")
        }
    }
}
