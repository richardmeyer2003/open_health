import XCTest
@testable import OuraApp

final class SleepStageReportTests: XCTestCase {
    func testDisplayAggregationPreservesDurationsAndAwakeRule() throws {
        var row = NightRow(start_unix: 1000, end_unix: 1900)
        row.staging_source = "ring"
        row.stages_full = [4,4,4,4,2,2,2,2,2,2, 1,1,1,2,2,2,3,3,4,4, 3,3,3,3,3,3,3,3,3,3]
        let chart = try XCTUnwrap(SleepTimeline(night: row))
        XCTAssertFalse(chart.estimated)
        XCTAssertEqual(chart.blocks.map(\.code), [4, 1, 3])
        XCTAssertEqual(chart.seconds, [0, 90, 270, 360, 180])
        XCTAssertEqual(chart.asleep, 720)
        XCTAssertEqual(chart.percent(3), 50)
        XCTAssertNil(chart.percent(4))
    }

    func testGapsKeepTheirClockPositionEvenWithCompactedCache() throws {
        var row = NightRow(start_unix: 1000, end_unix: 1900)
        row.staging_source = "nssa"
        row.stages_t0_unix = 990
        row.stages_full = [Int](repeating: 2, count: 10) + [Int](repeating: 0, count: 10) + [Int](repeating: 2, count: 10)
        row.stages_5min = [2, 2]
        let chart = try XCTUnwrap(SleepTimeline(night: row))
        XCTAssertEqual(chart.blocks.map(\.start), [0, 590])
        XCTAssertEqual(chart.blocks.map(\.end), [290, 890])
        XCTAssertFalse(chart.complete)
        XCTAssertNil(chart.percent(2))
        XCTAssertEqual(chart.seconds[4], 0)
    }

    func testFlatSignalsDoNotCreatePeriodicREMOrDeepSleep() throws {
        var row = night()
        let samples = stride(from: 0, through: 7 * 3600, by: 300).map { Double(row.start_unix!) + Double($0) }
        row.series_t = NightTimedSeries(hr: samples.map { [$0, 60] }, hrv: samples.map { [$0, 40] },
                                        motion: [[samples[0], 0]])
        XCTAssertNil(Sleep.estimatedStagesForReport(night: row))
        row.series_t?.hrv[4][1] = 42
        row.series_t?.motion = [[samples[25], 24]]
        let active = try XCTUnwrap(Sleep.estimatedStagesForReport(night: row))
        XCTAssertEqual(active[250], 4)
        XCTAssertEqual(active[270], 2)
        XCTAssertFalse(active.contains(3) || active.contains(1))
    }

    func testPartialRecordingIsNotStretchedToFillBedtime() throws {
        var row = NightRow(start_unix: 1000, end_unix: 4600)
        row.stages_full = Array(repeating: 3, count: 40)
        row.stages_t0_unix = 1600
        row.staging_source = "ring"
        let chart = try XCTUnwrap(SleepTimeline(night: row))
        XCTAssertFalse(chart.complete)
        XCTAssertEqual(chart.blocks.first?.start, 600)
        XCTAssertEqual(chart.blocks.last?.end, 1800)
        XCTAssertEqual(chart.asleep, 1200)
        XCTAssertNil(chart.percent(3))
    }

    func testFiveMinuteOnlyRecordingWinsAndFullGridIsNotShiftedTwice() throws {
        var row = night()
        row.stages_5min = [1, 3]
        row.stages_t0_unix = Double(row.start_unix!) + 600
        let partial = try XCTUnwrap(SleepTimeline(night: row))
        XCTAssertEqual(partial.blocks.map(\.start), [600, 900])
        XCTAssertFalse(partial.estimated)
        XCTAssertNil(partial.estimatedEfficiency)
        row.stages_full = Array(repeating: 2, count: 840)
        row.staging_source = "nssa"
        let full = try XCTUnwrap(SleepTimeline(night: row))
        XCTAssertEqual(full.blocks.first?.start, 0)
        XCTAssertTrue(full.complete)
        XCTAssertEqual(full.seconds[2], row.durationS)
    }

    func testEstimateFollowsMeasuredChangesWithoutAStageQuota() throws {
        var row = night()
        let times = (0...84).map { Double(row.start_unix!) + Double($0 * 300) }
        let pulse: [[Double]] = times.enumerated().map { i, t in
            [t, (16...24).contains(i) ? 52 : ((51...57).contains(i) ? 68 : 60)]
        }
        let hrv: [[Double]] = times.enumerated().map { i, t in [t, (51...57).contains(i) ? 22 : 40] }
        row.series_t = NightTimedSeries(hr: pulse, hrv: hrv, motion: [[times[0], 5]])
        let chart = try XCTUnwrap(SleepTimeline(night: row))
        XCTAssertTrue(chart.estimated)
        XCTAssertTrue(chart.complete)
        XCTAssertGreaterThan(chart.seconds[1], 0)
        XCTAssertGreaterThan(chart.seconds[3], 0)
        XCTAssertNil(row.stages_full)
        XCTAssertNil(row.efficiency)
    }

    private func night() -> NightRow {
        let start: Int64 = 1_796_184_000
        let duration: Int64 = 7 * 3600
        let samples = stride(from: 0, through: Int(duration), by: 300)
            .filter { !(2 * 3600 < $0 && $0 < 3 * 3600) }
        let hr = samples.map { offset in
            [Double(start) + Double(offset), offset < 3600 ? 61.0 : 54.0]
        }
        let hrv = samples.map { offset in
            [Double(start) + Double(offset), offset < 4 * 3600 ? 27.0 : 41.0]
        }
        return NightRow(ymd: "2026-12-02", start_unix: start, end_unix: start + duration,
                        in_bed_h: 7, series_t: NightTimedSeries(hr: hr, hrv: hrv,
                            motion: [[Double(start) + 60, 8], [Double(start + duration) - 60, 9]]))
    }

    func testSleepReportEstimatesFromSavedSignalsWithoutFillingMissingHour() throws {
        let row = night()
        let stages = try XCTUnwrap(Sleep.estimatedStagesForReport(night: row))
        XCTAssertEqual(stages.count, 840)
        XCTAssertTrue(stages.contains { (1...3).contains($0) })
        XCTAssertEqual(stages[300], 0, "The middle of the hour without HR or HRV must remain a gap")
        XCTAssertFalse(row.hasHypnogram, "A display estimate must never become recorded staging")
    }

    func testSleepReportDoesNotReplaceRecordedStagesOrEstimateFromMissingHRV() {
        var row = night()
        row.stages_full = [4, 2, 1, 3]
        row.staging_source = "ring"
        XCTAssertNil(Sleep.estimatedStagesForReport(night: row))
        XCTAssertEqual(row.hypnogram, [4, 2, 1, 3])

        row.stages_full = nil
        row.staging_source = nil
        row.series_t?.hrv = []
        XCTAssertNil(Sleep.estimatedStagesForReport(night: row))
    }
}
