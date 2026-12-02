import Foundation
let anchor = ContinuousClock.now
func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    precondition(condition(), label)
}
let normal = LicenseCountdown(remainingSeconds: 90061, lifetime: false, checkedAt: anchor)!
expect(normal.text(at: anchor) == "1d 1h 1m 1s", "days/hours/minutes/seconds")
expect(normal.text(at: anchor.advanced(by: .seconds(1))) == "1d 1h 1m 0s", "one-second tick")
expect(normal.text(at: anchor.advanced(by: .seconds(90061))) == "Expirada", "exact expiration")
expect(normal.remaining(at: anchor.advanced(by: .seconds(100000))) == 0, "no negative countdown")
let hour = LicenseCountdown(remainingSeconds: 3600, lifetime: false, checkedAt: anchor)!
expect(hour.text(at: anchor.advanced(by: .seconds(1))) == "0d 0h 59m 59s", "hour boundary")
let lifetime = LicenseCountdown(remainingSeconds: nil, lifetime: true, checkedAt: anchor)!
expect(lifetime.text(at: anchor.advanced(by: .seconds(1_000_000))) == "Vitalícia", "lifetime")
expect(LicenseCountdown(remainingSeconds: nil, lifetime: false) == nil, "missing duration denied")
expect(LicenseCountdown(remainingSeconds: -1, lifetime: false) == nil, "negative duration denied")
expect(LicenseCountdown(remainingSeconds: .infinity, lifetime: false) == nil, "infinite duration denied")
expect(LicenseCountdown(remainingSeconds: .nan, lifetime: false) == nil, "NaN duration denied")
print("License countdown: all checks passed")
