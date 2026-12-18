// swift-tools-version: 5.9
// Corvelis/irodori-tts-coreml v0.4.1 を同梱し、ANE回避パッチを当てたもの。
// iOS 27 の Core ML リグレッションで .cpuAndNeuralEngine のロードが
// "multi-function description syntax" エラーになるため .all に差し替え。
import PackageDescription

let package = Package(
    name: "IrodoriTTS",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "IrodoriTTSV5", targets: ["IrodoriTTSV5"]),
    ],
    targets: [
        .target(name: "IrodoriModelFiles"),
        .target(name: "IrodoriTTSV5", dependencies: ["IrodoriModelFiles"],
                resources: [.copy("PrivacyInfo.xcprivacy")],
                linkerSettings: [.linkedFramework("Accelerate"), .linkedFramework("AVFoundation"),
                                 .linkedFramework("CoreML")]),
    ]
)
