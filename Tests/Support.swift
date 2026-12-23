import Foundation

// 두 시험 실행 파일이 함께 쓰는 도구. work는 각 main.swift가 정한다
var failedCount = 0

// 앱 코드와 같이 main에서 돌린다(once, unmountAll은 main 전용)
@MainActor
func check(_ ok: Bool, _ title: String) {
    print("\(ok ? "통과" : "실패")  \(title)")
    if !ok { failedCount += 1 }
}

@MainActor
func names() -> [String] { targetVolumes().map(\.name).sorted() }

@MainActor
func output(_ path: String, _ arguments: [String]) -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = pipe
    try! process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

@MainActor
func attachedImages() -> Int {
    output("/usr/bin/hdiutil", ["info"]).split(separator: "\n")
        .filter { $0.hasPrefix("image-path") && $0.contains(work) }.count
}

@MainActor
func wait(_ seconds: TimeInterval, until condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    return true
}

@MainActor
func unmount(_ volumes: [Volume]) async -> [String] {
    await withCheckedContinuation { continuation in
        unmountAll(volumes, timeout: 20) { continuation.resume(returning: $0) }
    }
}
