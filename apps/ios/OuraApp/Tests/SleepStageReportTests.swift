import XCTest
@testable import OuraApp

final class SleepStageReportTests: XCTestCase {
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
