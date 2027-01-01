import Combine
import CoreData
import G7SensorKit
import LoopKit
import SwiftDate
import SwiftUI

extension NightscoutConfig {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() private var keychain: Keychain!
        @Injected() private var nightscoutManager: NightscoutManager!
        @Injected() private var glucoseStorage: GlucoseStorage!
        @Injected() private var healthKitManager: HealthKitManager!
        @Injected() private var cgmManager: FetchGlucoseManager!
        @Injected() private var storage: FileStorage!
        @Injected() var apsManager: APSManager!

        @Published var url = ""
        @Published var secret = ""
        @Published var message = ""
        @Published var isValidURL: Bool = false
        @Published var connecting = false
        @Published var backfilling = false
        @Published var isUploadEnabled = false // Allow uploads
        @Published var isDownloadEnabled = false // Allow downloads
        @Published var uploadGlucose = true // Upload Glucose
        @Published var uploadCGMSensorStates = false // Upload CGM Sensor States
        @Published var useLocalSource = false
        @Published var localPort: Decimal = 0
        @Published var units: GlucoseUnits = .mgdL
        @Published var dia: Decimal = 6
        @Published var maxBasal: Decimal = 2
        @Published var maxBolus: Decimal = 10
        @Published var isConnectedToNS: Bool = false
        @Published var secondaryUrl = ""
        @Published var secondarySecret = ""
        @Published var secondaryMessage = ""
        @Published var isTestingSecondary = false
        @Published var isSecondaryConfigured = false

        override func subscribe() {
            url = keychain.getValue(String.self, forKey: Config.urlKey) ?? ""
            secret = keychain.getValue(String.self, forKey: Config.secretKey) ?? ""
            secondaryUrl = keychain.getValue(String.self, forKey: Config.secondaryUrlKey) ?? ""
            secondarySecret = keychain.getValue(String.self, forKey: Config.secondarySecretKey) ?? ""
            isSecondaryConfigured = !secondaryUrl.isEmpty
            units = settingsManager.settings.units
            dia = settingsManager.pumpSettings.insulinActionCurve
            maxBasal = settingsManager.pumpSettings.maxBasal
            maxBolus = settingsManager.pumpSettings.maxBolus

            subscribeSetting(\.isUploadEnabled, on: $isUploadEnabled) { isUploadEnabled = $0 }
            subscribeSetting(\.isDownloadEnabled, on: $isDownloadEnabled) { isDownloadEnabled = $0 }
            subscribeSetting(\.useLocalGlucoseSource, on: $useLocalSource) { useLocalSource = $0 }
            subscribeSetting(\.localGlucosePort, on: $localPort.map(Int.init)) { localPort = Decimal($0) }
            subscribeSetting(\.uploadGlucose, on: $uploadGlucose, initial: { uploadGlucose = $0 })
            subscribeSetting(\.uploadCGMSensorStates, on: $uploadCGMSensorStates) { uploadCGMSensorStates = $0 }

            isConnectedToNS = nightscoutAPI != nil

            $isUploadEnabled
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] enabled in
                    guard let self = self else { return }
                    if enabled {
                        info(.nightscout, "Upload enabled")
                        Task {
                            do {
                                try await self.nightscoutManager.uploadProfiles()
                            } catch {
                                warning(.nightscout, "Profile upload failed", error: error)
                            }
                        }
                    } else {
                        info(.nightscout, "Upload disabled")
                    }
                }
                .store(in: &lifetime)
        }

        func connect() {
            if let CheckURL = url.last, CheckURL == "/" {
                let fixedURL = url.dropLast()
                url = String(fixedURL)
            }

            guard let url = URL(string: url), self.url.hasPrefix("https://") else {
                message = "Invalid URL"
                isValidURL = false
                return
            }

            connecting = true
            isValidURL = true
            message = ""

            provider.checkConnection(url: url, secret: secret.isEmpty ? nil : secret)
                .receive(on: DispatchQueue.main)
                .sink { completion in
                    switch completion {
                    case .finished: break
                    case let .failure(error):
                        self.message = "Error: \(error.localizedDescription)"
                    }
                    self.connecting = false
                } receiveValue: {
                    self.message = "Connected!"
                    self.keychain.setValue(self.url, forKey: Config.urlKey)
                    self.keychain.setValue(self.secret, forKey: Config.secretKey)
                    NightscoutObjectIdStore.shared.snapshot()
                    self.connecting = true
                    self.isConnectedToNS = self.nightscoutAPI != nil
                }
                .store(in: &lifetime)
        }

        private var nightscoutAPI: NightscoutAPI? {
            guard let urlString = keychain.getValue(String.self, forKey: NightscoutConfig.Config.urlKey),
                  let url = URL(string: urlString),
                  let secret = keychain.getValue(String.self, forKey: NightscoutConfig.Config.secretKey)
            else {
                return nil
            }
            return NightscoutAPI(url: url, secret: secret)
        }

        private func getMedianTarget(
            lowTargetValue: Decimal,
            lowTargetTime: String,
            highTarget: [NightscoutTimevalue],
            units: GlucoseUnits
        ) -> Decimal {
            if let idx = highTarget.firstIndex(where: { $0.time == lowTargetTime }) {
                let median = (lowTargetValue + highTarget[idx].value) / 2
                switch units {
                case .mgdL:
                    return Decimal(round(Double(median)))
                case .mmolL:
                    return Decimal(round(Double(median) * 10) / 10)
                }
            }
            return lowTargetValue
        }

        func backfillGlucose() async {
            await MainActor.run {
                backfilling = true
            }

            let glucose = await nightscoutManager.fetchGlucose(since: Date().addingTimeInterval(-1.days.timeInterval))

            if glucose.isNotEmpty {
                do {
                    try await glucoseStorage.storeGlucose(glucose)

                    Task.detached {
                        await self.healthKitManager.uploadGlucose()
                    }
                } catch let error as CoreDataError {
                    warning(.storage, "Failed to store backfilled glucose", error: error)
                    message = "Error: \(error.localizedDescription)"
                } catch {
                    warning(.storage, "Failed to store backfilled glucose", error: error)
                    message = "Error: \(error.localizedDescription)"
                }
            } else {
                debug(.nightscout, "No glucose to backfill")
            }

            await MainActor.run {
                self.backfilling = false
            }
        }

        /// Validates and tests the secondary (mirror) site, then stores it in the keychain.
        func saveSecondary() {
            var urlString = secondaryUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            while urlString.hasSuffix("/") {
                urlString.removeLast()
            }
            secondaryUrl = urlString

            guard let secondaryURL = URL(string: urlString), urlString.hasPrefix("https://") else {
                secondaryMessage = "Invalid URL"
                return
            }
            guard secondaryURL.host != URL(string: url)?.host else {
                secondaryMessage = "The secondary site must be different from the primary site."
                return
            }

            let secretValue = secondarySecret.trimmingCharacters(in: .whitespacesAndNewlines)
            isTestingSecondary = true
            secondaryMessage = ""

            provider.checkConnection(url: secondaryURL, secret: secretValue.isEmpty ? nil : secretValue)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] completion in
                    guard let self = self else { return }
                    self.isTestingSecondary = false
                    if case let .failure(error) = completion {
                        self.secondaryMessage = "Error: \(error.localizedDescription)"
                    }
                } receiveValue: { [weak self] in
                    guard let self = self else { return }
                    self.keychain.setValue(urlString, forKey: Config.secondaryUrlKey)
                    self.keychain.setValue(secretValue, forKey: Config.secondarySecretKey)
                    self.secondarySecret = secretValue
                    self.isSecondaryConfigured = true
                    self.secondaryMessage = "Connected! Uploads will also be sent to this site."
                }
                .store(in: &lifetime)
        }

        func clearSecondary() {
            keychain.removeObject(forKey: Config.secondaryUrlKey)
            keychain.removeObject(forKey: Config.secondarySecretKey)
            secondaryUrl = ""
            secondarySecret = ""
            secondaryMessage = ""
            isSecondaryConfigured = false
        }

        func delete() {
            keychain.removeObject(forKey: Config.urlKey)
            keychain.removeObject(forKey: Config.secretKey)
            clearSecondary()
            NightscoutObjectIdStore.shared.snapshot()
            url = ""
            secret = ""
            isConnectedToNS = false
        }
    }
}

extension NightscoutConfig.StateModel: SettingsObserver {
    func settingsDidChange(_: TrioSettings) {
        units = settingsManager.settings.units
    }
}
