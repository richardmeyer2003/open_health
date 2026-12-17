import SwiftUI

extension Sleep {
    /// Report-only heuristic for the model-free IPA. No clock-based cycle, target
    /// stage mix, or inference into missing heart data. Never persisted or exported.
    static func estimatedStagesForReport(night: NightRow) -> [Int]? {
        guard !night.hasHypnogram, night.stages_5min?.isEmpty != false,
              let timed = night.series_t, let start = night.start_unix, let end = night.end_unix,
              (3600...57600).contains(night.durationS) else { return nil }
        let count = Int(ceil(night.durationS / 30))
        func samples(_ raw: [[Double]]) -> [TimedSample] {
            (timedSamples(raw, startUnix: start, endUnix: end) ?? [])
                .filter { $0.value > 0 }.sorted { $0.unix < $1.unix }
        }
        let hr = samples(timed.hr), hrv = samples(timed.hrv), temp = samples(timed.temp)
        guard Set(hr.map(\.unix)).count >= 12, Set(hrv.map(\.unix)).count >= 6,
              let motion = timedSamples(timed.motion, startUnix: start, endUnix: end),
              motion.contains(where: { $0.value >= 0 }) else { return nil }

        // Interpolate only between close readings. Each edge gets at most half a
        // typical five-minute sampling interval. Isolated samples have no support.
        func grid(_ points: [TimedSample]) -> [Double?] {
            var values = [Double?](repeating: nil, count: count)
            for segment in contiguousSegments(points, maxGapSeconds: 600) {
                guard let first = segment.first, let last = segment.last, last.unix > first.unix else { continue }
                var i = 0
                for k in 0..<count {
                    let t = Double(start) + Double(k * 30) + 15
                    guard t >= first.unix - 150, t <= last.unix + 150 else { continue }
                    while i + 1 < segment.count && segment[i + 1].unix <= t { i += 1 }
                    let a = segment[i], b = segment[min(i + 1, segment.count - 1)]
                    let f = max(0, min(1, (t - a.unix) / max(1, b.unix - a.unix)))
                    values[k] = a.value + (b.value - a.value) * f
                }
            }
            return values
        }
        let pulse = grid(hr), variability = grid(hrv), temperature = grid(temp)
        var movement = [Double](repeating: 0, count: count)
        for sample in motion where sample.value > 0 {
            let i = min(count - 1, Int((sample.unix - Double(start)) / 30))
            movement[i] = max(movement[i], sample.value)
        }

        let supported = (0..<count).filter { pulse[$0] != nil && variability[$0] != nil }
        let covered = supported.reduce(0.0) { $0 + min(30, night.durationS - Double($1 * 30)) }
        guard covered >= 3600 else { return nil }
        let rates = supported.compactMap { pulse[$0] }
        let hrvValues = supported.compactMap { variability[$0] }
        // Flat traces cannot discriminate sleep stages. Avoid publishing a
        // whole night of "Light" with a seemingly perfect efficiency.
        guard (rates.max() ?? 0) - (rates.min() ?? 0) >= 1 ||
              (hrvValues.max() ?? 0) - (hrvValues.min() ?? 0) >= 1 else { return nil }
        let base = percentile(rates, 0.50)
        let spread = max(2, percentile(rates, 0.75) - percentile(rates, 0.25))
        let typicalHRV = percentile(hrvValues, 0.50)
        let typicalTemp = percentile(temperature.compactMap { $0 }, 0.50)
        var codes = [Int](repeating: 0, count: count)
        for i in supported {
            guard let bpm = pulse[i], let hrvNow = variability[i] else { continue }
            let window = max(0, i - 5)..<min(count, i + 6)
            let nearby = pulse[window].compactMap { $0 }
            let range = (nearby.max() ?? bpm) - (nearby.min() ?? bpm)
            let activity = movement[window].reduce(0, +)
            // Slow changes across the night can obscure a local dip or rise.
            // Compare against nearby readings too, stopping at either edge of a gap.
            var lo = i, hi = i
            while lo > max(0, i - 30), pulse[lo - 1] != nil, variability[lo - 1] != nil { lo -= 1 }
            while hi < min(count - 1, i + 30), pulse[hi + 1] != nil, variability[hi + 1] != nil { hi += 1 }
            let context = pulse[lo...hi].compactMap { $0 }
            let local = context.reduce(0, +) / Double(context.count)
            let shift = (bpm - base) / spread
            let excursion = (bpm - local) / max(2, spread * 0.5)
            let elevated = shift >= 0.4 || (shift >= 0 && excursion >= 0.5)
            let low = shift <= -0.4 || (shift <= 0 && excursion <= -0.5)
            let warm = temperature[i].map { $0 > typicalTemp + 0.1 } ?? false
            // Independent cues must agree. Motion can mark a wake bout, but
            // quiet, elevated HR alone cannot distinguish REM from wake.
            if movement[i] >= 12 || activity >= 20 || (activity >= 8 && elevated) {
                codes[i] = 4
            } else if activity <= 2 && low && range <= max(2, spread * 0.5)
                        && (hrvNow >= typicalHRV || warm) {
                codes[i] = 1
            } else if activity <= 4 && elevated
                        && (range >= max(2, spread * 0.3) || hrvNow < typicalHRV * 0.85) {
                codes[i] = 3
            } else {
                codes[i] = 2
            }
        }
        // Require sustained evidence for REM/deep. Keep wake events and gaps intact.
        var i = 0
        while i < count {
            var j = i + 1
            while j < count && codes[j] == codes[i] { j += 1 }
            if (codes[i] == 1 || codes[i] == 3) && j - i < 6 {
                for k in i..<j { codes[k] = 2 }
            }
            i = j
        }
        return codes
    }
}

/// Coordinates are seconds from the selected bedtime. Display aggregation never
/// changes durations or the underlying 30-second record.
struct SleepTimeline {
    struct Block {
        var start: Double
        var end: Double
        let code: Int
    }

    let duration: Double
    let estimated: Bool
    let complete: Bool
    let blocks: [Block]
    let seconds: [Double]
    var asleep: Double { seconds[1] + seconds[2] + seconds[3] }
    var estimatedEfficiency: Double? {
        guard estimated && complete else { return nil }
        return (100 * asleep / duration).rounded()
    }

    func percent(_ code: Int) -> Int? {
        guard complete, (1...3).contains(code), asleep > 0 else { return nil }
        return Int((100 * seconds[code] / asleep).rounded())
    }

    init?(night: NightRow) {
        let span = night.durationS
        guard span.isFinite, span > 0, span <= 48 * 3600 else { return nil }
        duration = span
        let stages: [Int]
        let step: Double
        let offset: Double
        let recorded = night.hasHypnogram || night.stages_5min?.isEmpty == false
        estimated = !recorded || night.staging_source == "signals"
        let anchor = night.stages_t0_unix.flatMap { t in night.start_unix.map { t - Double($0) } } ?? 0
        if night.hasHypnogram {
            stages = night.analysisStages
            // Older summaries may contain only a downsampled series.
            let native = night.stages_full != nil || abs(Double(stages.count) * 30 - span) < 31
            step = native ? 30 : span / Double(stages.count)
            // A full-night multi-period grid already includes any leading
            // periods. Its main-period anchor can be much later than bedtime.
            let fullGrid = abs(Double(stages.count) * 30 - span) < 31
            offset = native && (!fullGrid || abs(anchor) < 30) ? anchor : 0
        } else if let five = night.stages_5min, !five.isEmpty {
            stages = five
            step = 300
            offset = anchor
        } else {
            guard let fallback = Sleep.estimatedStagesForReport(night: night) else { return nil }
            stages = fallback
            step = 30
            offset = 0
        }
        var totals = [Double](repeating: 0, count: 5)
        var result: [Block] = []
        func edge(_ index: Int) -> Double { min(span, max(0, offset + Double(index) * step)) }
        func append(_ code: Int, from: Int, to: Int) {
            let a = edge(from), b = edge(to)
            guard b > a else { return }
            if let last = result.last, last.code == code, last.end == a {
                result[result.count - 1].end = b
            } else {
                result.append(Block(start: a, end: b, code: code))
            }
        }
        for i in stages.indices where (1...4).contains(stages[i]) {
            totals[stages[i]] += edge(i + 1) - edge(i)
        }
        guard totals.reduce(0, +) > 0 else { return nil }
        let width = step == 30 ? 10 : 1
        for i in stride(from: 0, to: stages.count, by: width) {
            let j = min(i + width, stages.count)
            let slice = stages[i..<j]
            // Aggregate intact windows only. Never compact a gap, bridge it
            // with a connector, or shift later stages to an earlier time.
            if slice.count >= 5, slice.allSatisfy({ (1...4).contains($0) }),
               let code = Sleep.aggregate5Min(Array(slice)).first {
                append(code, from: i, to: j)
            } else {
                for k in i..<j where (1...4).contains(stages[k]) {
                    append(stages[k], from: k, to: k + 1)
                }
            }
        }
        seconds = totals
        blocks = result
        complete = (!recorded || night.staging_complete != false) && edge(0) == 0
            && stages.allSatisfy { (1...4).contains($0) }
            && span - totals.reduce(0, +) < 31
    }
}

struct SleepStageCard: View {
    let night: NightRow
    let timeline: SleepTimeline
    @State private var selected: Double?
    @Environment(\.dynamicTypeSize) private var type
    @ScaledMetric(relativeTo: .caption) private var tickWidth: CGFloat = 50
    @ScaledMetric(relativeTo: .caption) private var axisHeight: CGFloat = 26

    private var window: (a: Int, b: Int, span: Int)? {
        guard let start = night.start, let end = night.end, !start.isEmpty, !end.isEmpty else { return nil }
        return nightWindow(night)
    }

    private func time(_ minutes: Int, hourOnly: Bool = false) -> String {
        let h = (minutes / 60) % 24
        let part = hourOnly ? "" : String(format: ":%02d", minutes % 60)
        return "\(h % 12 == 0 ? 12 : h % 12)\(part) \(h < 12 ? "AM" : "PM")"
    }

    private var selection: String {
        guard let selected else { return "Awake, REM, light and deep, from top to bottom" }
        let instant = selected * timeline.duration
        let code = timeline.blocks.first { $0.start <= instant && instant < $0.end }?.code ?? 0
        guard let win = window else { return stageName(code) }
        return "\(time(win.a + Int(Double(win.span) * selected))) · \(stageName(code))"
    }

    private var movement: [(x: Double, value: Double)] {
        if let points = Sleep.timedSamples(night.series_t?.motion, startUnix: night.start_unix, endUnix: night.end_unix) {
            return points.filter { $0.value >= 0 }.map { ($0.fraction, $0.value) }
        }
        guard let series = night.series, let times = series.motion_time, times.count == series.motion.count else { return [] }
        return zip(times, series.motion).compactMap { x, v in
            (0...1).contains(x) && v.isFinite && v >= 0 ? (x, v) : nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                chart
                if let win = window { axis(win) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(timeline.estimated ? "Estimated sleep stages" : "Sleep stages")
            .accessibilityValue(selection)
            .accessibilityHint("Swipe up or down to move through the night in five-minute steps")
            .accessibilityAdjustableAction { direction in
                let step = 300 / timeline.duration
                switch direction {
                case .increment: selected = min(0.999999, (selected ?? -step) + step)
                case .decrement: selected = max(0, (selected ?? 1) - step)
                @unknown default: break
                }
            }

            let points = movement
            if !points.isEmpty {
                movementStrip(points)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach([4, 3, 2, 1], id: \.self) { code in
                    stageRow(code)
                }
            }
            if !timeline.complete {
                Text("Gaps show missing readings. Durations cover only the available data.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if timeline.asleep > 0 {
                Text("Percentages use time asleep, excluding awake time.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if timeline.estimated {
                Text("Estimated from overnight ring signals. These stages aren’t recorded by the ring.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .obsCard()
    }

    private var chart: some View {
        GeometryReader { proxy in
            Canvas { ctx, size in
                let row = size.height / 4
                let thickness = row * 0.61
                var previous: SleepTimeline.Block?
                for block in timeline.blocks {
                    let x = size.width * CGFloat(block.start / timeline.duration)
                    let width = size.width * CGFloat((block.end - block.start) / timeline.duration)
                    let y = (CGFloat(4 - block.code) + 0.5) * row
                    if let p = previous, p.end == block.start {
                        let from = (CGFloat(4 - p.code) + 0.5) * row
                        let connector = CGRect(x: x - 0.75, y: min(from, y), width: 1.5, height: abs(y - from))
                        ctx.fill(Path(connector), with: .linearGradient(
                            Gradient(colors: [Obs.stage(p.code), Obs.stage(block.code)]),
                            startPoint: CGPoint(x: x, y: from), endPoint: CGPoint(x: x, y: y)))
                    }
                    let rect = CGRect(x: x, y: y - thickness / 2, width: width, height: thickness)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: min(2, width / 2)), with: .color(Obs.stage(block.code)))
                    previous = block
                }
            }
            .overlay(Rectangle().strokeBorder(Obs.rule, lineWidth: 0.5))
            if let selected {
                Rectangle().fill(.primary).frame(width: 1)
                    .offset(x: proxy.size.width * CGFloat(selected))
            }
        }
        .frame(height: 128)
        .contentShape(Rectangle())
        .overlay {
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(minimumDistance: 0)
                        .onChanged { g in selected = min(0.999999, max(0, Double(g.location.x / max(1, proxy.size.width)))) }
                        .onEnded { _ in selected = nil })
            }
        }
        .overlay(alignment: .top) {
            if selected != nil {
                Text(selection).font(.caption.bold()).padding(5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .allowsHitTesting(false)
            }
        }
    }

    private func axis(_ win: (a: Int, b: Int, span: Int)) -> some View {
        HStack(spacing: 0) {
            endpoint(win.a)
            Spacer(minLength: 2)
            endpoint(win.b)
        }
        .background {
            GeometryReader { proxy in
                let w = proxy.size.width
                let ticks = hourTicks(win).filter {
                    let x = w * CGFloat($0 - win.a) / CGFloat(win.span)
                    return min(x, w - x) > tickWidth * 1.9
                }
                let hourWidth = w * 60 / CGFloat(win.span)
                let skip = max(1, Int(ceil(tickWidth / max(1, hourWidth))))
                ForEach(ticks.indices.filter { $0.isMultiple(of: skip) }, id: \.self) { i in
                    let x = w * CGFloat(ticks[i] - win.a) / CGFloat(win.span)
                    if !type.isAccessibilitySize {
                        Text(time(ticks[i], hourOnly: true))
                            .font(.caption2).foregroundStyle(.secondary)
                            .position(x: x, y: proxy.size.height / 2)
                    }
                }
            }
        }
        .monospacedDigit()
    }

    private func endpoint(_ minutes: Int) -> some View {
        Text(time(minutes)).font(.caption.weight(.semibold))
            .lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 5).frame(minHeight: axisHeight)
            .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
    }

    private func movementStrip(_ points: [(x: Double, value: Double)]) -> some View {
        let peak = max(1, points.map(\.value).max() ?? 1)
        return VStack(spacing: 6) {
            Text("Movement").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            Canvas { ctx, size in
                let mid = size.height / 2
                ctx.fill(Path(CGRect(x: 0, y: mid, width: size.width, height: 0.5)), with: .color(Obs.rule))
                for point in points where point.value > 0 {
                    let intensity = CGFloat(point.value / peak)
                    let h = 4 + (size.height - 4) * intensity
                    let rect = CGRect(x: CGFloat(point.x) * (size.width - 1.6), y: mid - h / 2, width: 1.6, height: h)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 0.8), with: .color(Obs.ink.opacity(0.35 + 0.65 * Double(intensity))))
                }
            }.frame(height: 30)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Movement")
        .accessibilityValue("\(points.filter { $0.value > 0 }.count) readings with movement. See overnight signals for values.")
    }

    private func stageRow(_ code: Int) -> some View {
        let seconds = timeline.seconds[code]
        let duration = !timeline.complete && seconds == 0 ? "No reading" :
            (seconds > 0 && seconds < 60 ? "<1m" : debtDuration(seconds / 60))
        let ratio = seconds / max(1, timeline.seconds.max() ?? 1)
        let percent = timeline.percent(code)
        return HStack(spacing: 9) {
            if seconds > 0 {
                RoundedRectangle(cornerRadius: 4).fill(Obs.stage(code))
                    .frame(width: max(3, CGFloat(ratio) * (type.isAccessibilitySize ? 44 : 106)), height: 20)
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { rowText(code, duration, percent) }.fixedSize()
                VStack(alignment: .leading, spacing: 2) { rowText(code, duration, percent) }
            }
        }
        .font(.subheadline).monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func rowText(_ code: Int, _ duration: String, _ percent: Int?) -> some View {
        Text(stageName(code)).fontWeight(.semibold)
        Text(duration)
        if let percent { Text("\(percent)%").foregroundStyle(.secondary) }
    }
}
