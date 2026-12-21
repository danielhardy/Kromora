import Foundation

// Encode the production manifest value with the production coder on macOS.
// The standalone fixture models a clean snapshot's identity and contains no lease.
@main
struct MacFixture {
    static func main() throws {
        let manifest = PortablePackageManifest(
            libraryID: UUID(uuidString: "DA0E78A5-5FC8-423B-8A34-DA9E44D620CF")!,
            createdAt: Date(timeIntervalSince1970: 0), createdBy: "Mac fixture"
        )
        let data = try PackageJSONCoder.encode(manifest)
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        let acquired = Date(timeIntervalSince1970: 0)
        let previousWriter = PortablePackageLeaseInfo(
            ownerID: UUID(), deviceName: "Mac fixture", processID: 12345,
            hostID: "fixture", processStartedAt: "fixture", acquiredAt: acquired,
            heartbeatAt: acquired, expiresAt: acquired.addingTimeInterval(180)
        )
        try PackageJSONCoder.encode(previousWriter)
            .write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
}
