import Foundation

struct TestTally {
    private(set) var failures = 0

    mutating func check(_ ok: Bool, _ name: String) {
        print("\(ok ? "PASS" : "FAIL"): \(name)")
        if !ok { failures += 1 }
    }

    func finish(_ label: String) -> Never {
        print(failures == 0 ? "All \(label) checks passed" : "\(failures) \(label) check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
