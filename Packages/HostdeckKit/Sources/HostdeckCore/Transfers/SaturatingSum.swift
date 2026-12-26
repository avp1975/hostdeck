extension FixedWidthInteger {
    /// The sum, or the largest (smallest) number where it does not fit. For sums of file sizes: a server may give any
    /// size, and `+` would end the app on an overflow.
    public func addingSaturated(_ other: Self) -> Self {
        let (sum, overflows) = addingReportingOverflow(other)
        return overflows ? (other < 0 ? .min : .max) : sum
    }
}
