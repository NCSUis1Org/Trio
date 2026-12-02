import Foundation

extension NightscoutFanoutUploader {
    /// Encodes any `Encodable` Nightscout payload once and fans it out to all enabled targets.
    func uploadEncodable<Payload: Encodable>(
        _ payload: Payload,
        label: String,
        targets: [NightscoutUploadTarget],
        encoder: JSONEncoder = JSONEncoder(),
        sendData: @escaping @Sendable (NightscoutUploadTarget, Data) async throws -> Void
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
