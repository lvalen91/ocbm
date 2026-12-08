// VehicleState.swift — value model of the vehicle data the Mac host can author for the phone.
//
// Foundation-only (compiled by tests/run_tests.sh). Plan item G6. `fix` feeds the iAP2
// LocationInformation path (LocationFeed.swift); the remaining fields are the model for
// VehicleStatus (0xA101), which no code sends.

import Foundation

/// One position fix. `time` is the source's own fix time (LocationFeed refuses a fix older than
/// `LocationFeed.maxFixAge` by this field).
struct GPSFix: Equatable, Sendable {
    /// Degrees, north positive.
    var latitude: Double
    /// Degrees, east positive.
    var longitude: Double
    /// Metres above mean sea level; nil = unknown (GGA altitude fields left empty).
    var altitudeM: Double?
    /// Metres per second; nil = unknown (RMC speed field left empty).
    var speedMps: Double?
    /// Degrees true, 0 ..< 360; nil = unknown (RMC course field left empty).
    var headingDeg: Double?
    /// nil = unknown (GGA HDOP field left empty).
    var hdop: Double?
    /// nil = unknown (GGA satellites field left empty).
    var satellites: Int?
    /// Horizontal accuracy, metres; nil = the source states none (fixed point, file replay). Read by
    /// the Android Auto location sensor only (AALocationSensor.swift); no NMEA field carries it.
    var horizontalAccuracyM: Double?
    var time: Date

    init(latitude: Double, longitude: Double, altitudeM: Double? = nil, speedMps: Double? = nil,
         headingDeg: Double? = nil, hdop: Double? = nil, satellites: Int? = nil,
         horizontalAccuracyM: Double? = nil, time: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeM = altitudeM
        self.speedMps = speedMps
        self.headingDeg = headingDeg
        self.hdop = hdop
        self.satellites = satellites
        self.horizontalAccuracyM = horizontalAccuracyM
        self.time = time
    }

    /// Latitude within ±90, longitude within ±180, both finite.
    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
    }
}

struct VehicleState: Equatable, Sendable {
    enum Gear: String, Sendable, CaseIterable { case park, reverse, neutral, drive }

    /// Last fix taken from the active location source.
    var fix: GPSFix?
    var rangeKm: Double?
    var outsideTemperatureC: Double?
    var batteryMinKWh: Double?
    var batteryCurrentKWh: Double?
    var batteryMaxKWh: Double?
    var charging: Bool?
    var gear: Gear?
    /// When a non-position field was last written.
    var statusTime: Date?
}
