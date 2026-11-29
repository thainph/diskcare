import CoreGraphics

/// Rectangles whose areas are proportional to values, as close to squares as possible.
public enum Treemap {
    /// Squarified treemap (Bruls, Huizing, van Wijk): rows along the shorter side, each row as close to
    /// square tiles as possible. Returns one rectangle per value, in the order given; values that are not
    /// positive (or not finite) get `.zero` and take no room.
    public static func squarify(_ values: [Double], in rect: CGRect) -> [CGRect] {
        let order = values.indices.filter { values[$0] > 0 && values[$0].isFinite }
        let total = order.reduce(0) { $0 + values[$1] }
        guard total > 0, rect.width > 0, rect.height > 0 else { return values.map { _ in .zero } }
        let scale = Double(rect.width * rect.height) / total
        var result = Array(repeating: CGRect.zero, count: values.count)
        var remaining = rect
        var index = 0
        func worst(_ row: [Double], side: Double) -> Double {
            let sum = row.reduce(0, +)
            guard let maxValue = row.max(), let minValue = row.min(), sum > 0, minValue > 0 else { return .infinity }
            return max(side * side * maxValue / (sum * sum), (sum * sum) / (side * side * minValue))
        }
        while index < order.count {
            let side = Double(min(remaining.width, remaining.height))
            var row: [Int] = [order[index]]
            index += 1
            while index < order.count {
                let current = row.map { values[$0] * scale }
                let next = current + [values[order[index]] * scale]
                if worst(next, side: side) <= worst(current, side: side) {
                    row.append(order[index])
                    index += 1
                } else {
                    break
                }
            }
            let rowArea = row.reduce(0) { $0 + values[$1] * scale }
            if remaining.width >= remaining.height {
                // Column on the left.
                let width = CGFloat(rowArea / Double(remaining.height))
                var y = remaining.minY
                for item in row {
                    let height = CGFloat(values[item] * scale) / width
                    result[item] = CGRect(x: remaining.minX, y: y, width: width, height: height)
                    y += height
                }
                remaining = CGRect(x: remaining.minX + width, y: remaining.minY, width: max(0, remaining.width - width), height: remaining.height)
            } else {
                // Row on top.
                let height = CGFloat(rowArea / Double(remaining.width))
                var x = remaining.minX
                for item in row {
                    let width = CGFloat(values[item] * scale) / height
                    result[item] = CGRect(x: x, y: remaining.minY, width: width, height: height)
                    x += width
                }
                remaining = CGRect(x: remaining.minX, y: remaining.minY + height, width: remaining.width, height: max(0, remaining.height - height))
            }
        }
        return result
    }
}
