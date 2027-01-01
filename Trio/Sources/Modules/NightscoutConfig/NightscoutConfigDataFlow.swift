import Combine
import Foundation

enum NightscoutConfig {
    enum Config {
        static let urlKey = "NightscoutConfig.url"
        static let secretKey = "NightscoutConfig.secret"
        // Optional secondary (mirror) site; empty/absent means mirroring is off
        static let secondaryUrlKey = "NightscoutConfig.secondary.url"
        static let secondarySecretKey = "NightscoutConfig.secondary.secret"
    }
}

protocol NightscoutConfigProvider: Provider {
    func checkConnection(url: URL, secret: String?) -> AnyPublisher<Void, Error>
}
