// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MirageCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "MirageCore", targets: ["MirageCore"])],
    dependencies: [.package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20")],
    targets: [
        .target(name: "MirageCore", dependencies: ["ZIPFoundation"], resources: [.copy("Licenses")]),
        .testTarget(name: "MirageCoreTests", dependencies: ["MirageCore", "ZIPFoundation"],
                    resources: [.process("Fixtures")])
    ]
)
