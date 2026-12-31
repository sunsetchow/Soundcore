// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NativeMicKit",
    platforms: [.macOS(.v12)],
    products: [.library(name: "OpenBeanKit", targets: ["OpenBeanKit"])],
    targets: [
        .target(name: "OpenBeanKit"),
        .testTarget(name: "OpenBeanKitTests", dependencies: ["OpenBeanKit"])
    ]
)
