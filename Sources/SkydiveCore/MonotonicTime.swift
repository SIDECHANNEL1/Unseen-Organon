import Darwin

public enum MonotonicTime: Sendable {
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t(numer: 0, denom: 0)
        _ = mach_timebase_info(&info)
        let numer = UInt64(max(info.numer, 1))
        let denom = UInt64(max(info.denom, 1))
        return (numer, denom)
    }()

    public static func nowTicks() -> UInt64 {
        Darwin.mach_continuous_time()
    }

    public static func nowNanoseconds() -> UInt64 {
        ticksToNanoseconds(nowTicks())
    }

    public static func ticksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let (numer, denom) = timebase
        if numer == denom {
            return ticks
        }
        let product = ticks.multipliedFullWidth(by: numer)
        if product.high >= denom {
            return UInt64.max
        }
        return denom.dividingFullWidth(product).quotient
    }

    public static func nanosecondsToTicks(_ nanoseconds: UInt64) -> UInt64 {
        let (numer, denom) = timebase
        if numer == denom {
            return nanoseconds
        }
        let product = nanoseconds.multipliedFullWidth(by: denom)
        if product.high >= numer {
            return UInt64.max
        }
        return numer.dividingFullWidth(product).quotient
    }

    public static func elapsedNanoseconds(from startTicks: UInt64, to endTicks: UInt64) -> UInt64 {
        guard endTicks >= startTicks else {
            return 0
        }
        return ticksToNanoseconds(endTicks - startTicks)
    }

    public static func elapsedMilliseconds(from startTicks: UInt64, to endTicks: UInt64) -> Double {
        Double(elapsedNanoseconds(from: startTicks, to: endTicks)) / 1_000_000.0
    }
}
