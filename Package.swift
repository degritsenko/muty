// swift-tools-version: 5.9
import PackageDescription
import Foundation

let sshDependencies = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/muty-deps/arm64-macos14").path

let package = Package(
    name: "muty",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "muty", targets: ["muty"])],
    dependencies: [.package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.20.0")],
    targets: [
        .systemLibrary(name: "CLibSSH"),
        .target(name: "SecureCRTSupport", exclude: ["README.md", "LICENSE"], publicHeadersPath: "include", cSettings: [.headerSearchPath(".")]),
        .executableTarget(name: "muty", dependencies: ["CLibSSH", "SecureCRTSupport", .product(name: "SwiftTerm", package: "SwiftTerm")], exclude: ["Resources/Kubernetes.png"],
            swiftSettings: [.unsafeFlags(["-Xcc", "-I\(sshDependencies)/include"])],
            linkerSettings: [.unsafeFlags(["-L\(sshDependencies)/lib", "-lssh"])])
    ]
)
