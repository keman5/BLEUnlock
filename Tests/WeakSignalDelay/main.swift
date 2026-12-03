import Foundation

var signal = WeakSignalDelay()

func isAway(_ rssi: Int, average: Int, at time: TimeInterval) -> Bool {
    signal.update(rssi: rssi, average: average, threshold: -65, now: time, delay: 5)
}

// A single weak sample cannot lock. A recovered reading clears the delay even if the average lags.
precondition(!isAway(-75, average: -70, at: 0))
precondition(!isAway(-60, average: -70, at: 6))
precondition(!isAway(-75, average: -70, at: 7))
precondition(!isAway(-75, average: -71, at: 11))
precondition(isAway(-75, average: -72, at: 12))

// Startup and changes of signal source start a new measurement window.
signal = WeakSignalDelay()
precondition(!isAway(-75, average: -75, at: 20))
precondition(!isAway(-75, average: -64, at: 25))
precondition(!isAway(-75, average: -70, at: 26))
precondition(isAway(-75, average: -72, at: 31))

print("Weak signal delay tests passed")
