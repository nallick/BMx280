//
//  BME280.swift
//
//  Adapted from Adafruit_BME280.cpp and the Bosch Sensortec BME280 datasheet.
//
//  Copyright © 2025 Nick Nallick. Licensed under the MIT License.
//

import Collections
import i2c
import Logging

#if canImport(FoundationExtensions)
import FoundationExtensions
#else
import Foundation
#endif

public struct BME280: Sendable {

    // MARK: - Public

    /// The data returned for each sample.
    ///
    /// - Parameters:
    ///   - temperature: The temperature in degrees celcius (°C).
    ///   - pressure: The barometric pressure in hectopascals (hPa).
    ///   - humidity: The humidity in percent relative humidity (%RH).
    ///   - address: The i2c address of this chip.
    ///
    public typealias Sample = (temperature: Double, pressure: Double, humidity: Double, address: Int)

    public let address: Int

    public var isReachable: Bool { get async { await i2c.isReachable(at: address) }}
    public var isBusy: Bool { get async throws { try await i2c.read(from: address, command: Register.status.rawValue) & 0x8 != 0 }}

    public enum Filter: UInt8, Sendable {
        case off, x2, x4, x8, x16
    }

    public enum Mode: UInt8, Sendable {
        case sleep, forced, normal = 3
    }

    public enum OverSampling: UInt8, Sendable {
        case none, x1, x2, x4, x8, x16
    }

    public enum StandbyDuration: UInt8, Sendable {
        case ms1, ms62, ms125, ms250, ms500, ms1000, ms10, ms20   // milliseconds
    }

    /// Creates a new BME280 structure.
    ///
    /// - Parameters:
    ///   - address: The BME280 chip address on the i2c bus.
    ///   - filter: The filter configuration.
    ///   - humiditySampling: The measurement humidity sampling mode.
    ///   - i2cBus: The i2c bus the chip is connected to.
    ///   - mode: The measurement mode.
    ///   - pressureSampling: The measurement pressure sampling mode.
    ///   - standby: The standby duration configuration.
    ///   - temperatureSampling: The measurement temperature sampling mode.
    ///   - expectedChipID: The identifier expected for the chip, or a negative number to ignore the chip ID. This must match the identifier reported by the chip.
    ///
    ///   - Throws: Any error encountered.
    ///
    public init(
        address: Int,
        filter: Filter = .off,
        humiditySampling: OverSampling = .x16,
        i2cBus: I2CBus,
        mode: Mode = .normal,
        pressureSampling: OverSampling = .x16,
        standby: StandbyDuration = .ms125,
        temperatureSampling: OverSampling = .x16,
        chip expectedChipID: Int = 0x60
    ) async throws {
        if expectedChipID >= 0 {
            let chipID = try await Self.chipId(on: i2cBus, address: address)
            guard chipID == expectedChipID else { throw Failure.unexpectedChipIdentifier(chipID) }
        }

        try await Self.reset(i2cBus: i2cBus, address: address)

        self.i2c = i2cBus
        self.address = address
        self.calibration = try await Calibration(i2cBus: i2cBus, address: address)

        try await self.setSampling(filter: filter, humiditySampling: humiditySampling, mode: mode, pressureSampling: pressureSampling, standby: standby, temperatureSampling: temperatureSampling)
    }

    /// Read a device measurement in degrees celsius temperature and hPa barametric pressure.
    ///
    /// - Throws: Any I/O errors encountered.
    ///
    /// - Returns: The measured sample.
    ///
    public func measurement() async throws -> Sample {
        // read all three data points as one block to prevent a race condition with ongoing measurements on the chip, then unpack the block
        let byteCount = 8   // pressure and temperature are unsigned 20-bit values (3 bytes each), humidity is an unsigned 16-bit value (2 bytes)
        let data = try await i2c.readI2CBlock(from: address, command: Register.pressureData.rawValue, length: byteCount)
        guard data.count == byteCount else { throw I2CBus.Failure(.read, detail: "BME280 i2c read failed") }
        let rawPressure = data[0...2].withUnsafeBytes({ unsafe $0.bindMemory(to: UInt32.self).baseAddress?.pointee })!.byteSwapped >> 12
        let rawTemperature = data[3...5].withUnsafeBytes({ unsafe $0.bindMemory(to: UInt32.self).baseAddress?.pointee })!.byteSwapped >> 12
        let rawHumidity = data[6...7].withUnsafeBytes({ unsafe $0.bindMemory(to: UInt16.self).baseAddress?.pointee })!.byteSwapped

        var intermediateResult: Int32 = 0
        let compensatedTemperature = compensatedTemperature(Double(rawTemperature), &intermediateResult)
        let compensatedPressure = compensatedPressure(Double(rawPressure), intermediateResult)
        let compensatedHumidity = compensatedHumidity(Double(rawHumidity), intermediateResult)
        return (compensatedTemperature, compensatedPressure, compensatedHumidity, address)
    }

    /// Configure the BME280 chip settings.
    ///
    /// - Parameters:
    ///   - filter: The filter configuration.
    ///   - humiditySampling: The measurement humidity sampling mode.
    ///   - mode: The measurement mode.
    ///   - pressureSampling: The measurement pressure sampling mode.
    ///   - standby: The standby duration configuration.
    ///   - temperatureSampling: The measurement temperature sampling mode.
    ///
    /// - Throws: Any I/O errors encountered.
    ///
    public mutating func setSampling(filter: Filter, humiditySampling: OverSampling, mode: Mode, pressureSampling: OverSampling, standby: StandbyDuration, temperatureSampling: OverSampling) async throws {
        configurationRegister = Configuration(standbyDuration: standby, filter: filter, spi3WireEnabled: false)
        measurementRegister = Measurement(temperatureOversampling: temperatureSampling, pressureOversampling: pressureSampling, mode: mode)

        let address = address
        let configurationRegisterValue = configurationRegister.value
        let measurementRegisterValue = measurementRegister.value
        try await i2c.withIsolatedContext { context in
            // writes to Register.controlHumidity are only accepted on write to Register.control; sleep before setting configuration
            try context.write(to: address, command: Register.control.rawValue, value: Mode.sleep.rawValue)
            try context.write(to: address, command: Register.configuration.rawValue, value: configurationRegisterValue)
            try context.write(to: address, command: Register.controlHumidity.rawValue, value: humiditySampling.rawValue)
            try context.write(to: address, command: Register.control.rawValue, value: measurementRegisterValue)
        }
    }

    /// Resets the BME280 chip.
    ///
    /// - Parameters:
    ///   - i2cBus: The i2c bus the chip is connected to.
    ///   - address: The BMP280 chip address on the i2c bus.
    ///
    public static func reset(i2cBus: I2CBus, address: Int) async throws {
        let softwareResetValue: UInt8 = 0xB6
        try await i2cBus.write(to: address, command: Register.softReset.rawValue, value: softwareResetValue)
        try await Task.sleep(for: .milliseconds(4))
    }

    /// Calculates the approximate altitude using barometric pressure and the supplied sea level pressure as a reference.
    ///
    /// - Parameters:
    ///   - pressure: The atmospheric barometric pressure in hPa.
    ///   - seaLevel: The barometric pressure at sea level in hPa.
    ///
    /// - Returns: The approximate altitude above sea level in meters.
    ///
    public static func altitude(atmospheric pressure: Double, seaLevel: Double) -> Double {
        44330.0*(1.0 - pow(pressure/seaLevel, 0.1903))
    }

    /// Calculates the pressure at sea level from the specified altitude and atmospheric pressure.
    ///
    /// - Parameters:
    ///   - pressure: The atmospheric barometric pressure in hPa.
    ///   - altitude: The altitude in meters.
    ///
    /// - Returns: The approximate barometric pressure at sea level in hPa.
    ///
    /// - Note: Equation taken from BMP180 datasheet (page 17): http://www.adafruit.com/datasheets/BST-BMP180-DS000-09.pdf
    ///         Using the equation from wikipedia can give bad results at high altitude.  See this thread for more information: http://forums.adafruit.com/viewtopic.php?f=22&t=58064
    ///
    public static func pressureAtSeaLevel(atmospheric pressure: Double, altitude: Double) -> Double {
        pressure/pow(1.0 - (altitude/44330.0), 5.255)
    }

    /// Compute the standard barometric pressure deviation for a specified elevation.
    ///
    /// - Parameter elevation: The elevation (in feet above sea level).
    ///
    /// - Returns: The offset from the measured pressure to calibrated barometric pressure at the specified elevation (in hPa).
    ///
    /// - Note: This uses a fourth order parametric curve fit to the table from Novalynx Corp at https://novalynx.com/manuals/bp-elevation-correction-tables.pdf
    ///
    public static func barometricPressureDeviation(for elevation: Int) -> Double {
        let elevation1 = Double(elevation)
        let elevation2 = elevation1*elevation1
        let elevation3 = elevation2*elevation1
        return 6.578e-12*elevation3 - 5.49e-7*elevation2 + 0.0366*elevation1 + 0.0033
    }

    /// Convert hectopascals to inches of mercury.
    ///
    /// - Parameter hPa: The hectopascals value to convert.
    ///
    /// - Returns: The converted value in inches of mercury.
    ///
    @inlinable public static func pressureToInchesMercury(hPa: Double) -> Double {
        hPa*0.02952998057228
    }

    /// Get the identifier of the BME280 chip at a specific address on an i2c bus.
    ///
    /// - Parameters:
    ///   - i2cBus: The i2c bus.
    ///   - address: The chip address on the bus.
    ///
    /// - Throws: Any I/O errors encountered.
    ///
    /// - Returns: The chip identifier.
    ///
    public static func chipId(on i2cBus: I2CBus, address: Int) async throws -> UInt8 {
        try await i2cBus.read(from: address, command: Register.chipID.rawValue)
    }

    // MARK: - Private

    private let i2c: I2CBus
    private let calibration: Calibration
    private var configurationRegister = Configuration()
    private var measurementRegister = Measurement()

    private enum Register: UInt8, Sendable {
        case dig_T1 = 0x88
        case dig_T2 = 0x8A
        case dig_T3 = 0x8C
        case dig_P1 = 0x8E
        case dig_P2 = 0x90
        case dig_P3 = 0x92
        case dig_P4 = 0x94
        case dig_P5 = 0x96
        case dig_P6 = 0x98
        case dig_P7 = 0x9A
        case dig_P8 = 0x9C
        case dig_P9 = 0x9E
        case dig_H1 = 0xA1
        case dig_H2 = 0xE1
        case dig_H3 = 0xE3
        case dig_H4 = 0xE4
        case dig_H5 = 0xE5
        case dig_H6 = 0xE7
        case chipID = 0xD0
        case version = 0xD1
        case softReset = 0xE0
        case controlHumidity = 0xF2
        case status = 0xF3
        case control = 0xF4
        case configuration = 0xF5
        case pressureData = 0xF7
        case temperatureData = 0xFA
        case humidityData = 0xFD
    }

    private struct Calibration: Sendable {
        let dig_T1: Int32
        let dig_T2: Int32
        let dig_T3: Int32

        let dig_P1: Int32
        let dig_P2: Int32
        let dig_P3: Int32
        let dig_P4: Int32
        let dig_P5: Int32
        let dig_P6: Int32
        let dig_P7: Int32
        let dig_P8: Int32
        let dig_P9: Int32

        let dig_H1: Int32
        let dig_H2: Int32
        let dig_H3: Int32
        let dig_H4: Int32
        let dig_H5: Int32
        let dig_H6: Int32

        init(i2cBus: I2CBus, address: Int) async throws {

            // an indirect way of reading the entire calibration in one i2c operation the compiler can type-check
            let calibration = try await i2cBus.withIsolatedContext { context in
                let temperatureValues = (
                    Int32(try context.readUInt16(from: address, command: Register.dig_T1.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_T2.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_T3.rawValue)))
                let pressureValues = (
                    Int32(try context.readUInt16(from: address, command: Register.dig_P1.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P2.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P3.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P4.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P5.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P6.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P7.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P8.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_P9.rawValue)))
                let H4H5 = try context.readUInt24(from: address, command: Register.dig_H4.rawValue) // H4 and H5 are 12 bit signed integers with some nibbles interleaved
                let humidityValues = (
                    Int32(try context.readUInt8(from: address, command: Register.dig_H1.rawValue)),
                    Int32(try context.readInt16(from: address, command: Register.dig_H2.rawValue)),
                    Int32(try context.readUInt8(from: address, command: Register.dig_H3.rawValue)),
                    Int32(Int16(bitPattern: UInt16(((H4H5 & 0xFF0000) >> 8) | ((H4H5 & 0x0F00) >> 4))) >> 4),
                    Int32(Int16(bitPattern: UInt16(((H4H5 & 0xF000) >> 8) | ((H4H5 & 0xFF) << 8))) >> 4),
                    Int32(try context.readInt8(from: address, command: Register.dig_H6.rawValue)))
                return (temperature: temperatureValues, pressure: pressureValues, humidity: humidityValues)
            }

            self.dig_T1 = calibration.temperature.0
            self.dig_T2 = calibration.temperature.1
            self.dig_T3 = calibration.temperature.2
            self.dig_P1 = calibration.pressure.0
            self.dig_P2 = calibration.pressure.1
            self.dig_P3 = calibration.pressure.2
            self.dig_P4 = calibration.pressure.3
            self.dig_P5 = calibration.pressure.4
            self.dig_P6 = calibration.pressure.5
            self.dig_P7 = calibration.pressure.6
            self.dig_P8 = calibration.pressure.7
            self.dig_P9 = calibration.pressure.8
            self.dig_H1 = calibration.humidity.0
            self.dig_H2 = calibration.humidity.1
            self.dig_H3 = calibration.humidity.2
            self.dig_H4 = calibration.humidity.3
            self.dig_H5 = calibration.humidity.4
            self.dig_H6 = calibration.humidity.5
        }
    }

    private struct Configuration: Sendable {
        let value: UInt8

        init() {
            self.value = 0
        }

        init(standbyDuration: StandbyDuration, filter: Filter, spi3WireEnabled: Bool) {
            self.value = (standbyDuration.rawValue << 5) | (filter.rawValue << 2) | (spi3WireEnabled ? UInt8(1) : UInt8(0))
        }
    }

    private struct Measurement: Sendable {
        let value: UInt8

        init() {
            self.value = 0
        }

        init(temperatureOversampling: OverSampling, pressureOversampling: OverSampling, mode: Mode) {
            self.value = (temperatureOversampling.rawValue << 5) | (pressureOversampling.rawValue << 2) | mode.rawValue
        }
    }

    /// Calculate the calibrated temperature from a measured temperature using 32-bit integers.
    /// Adapted from BME280_compensate_T_int32 in the BME280 data sheet.
    ///
    /// - Parameters:
    ///   - adc_T: The temperature measurement to adjust.
    ///   - t_fine: The intermediate temperature value used to calculate the calibrated pressure.
    ///
    /// - Returns: Temperature in DegC, resolution is 0.01 DegC.
    ///            Output value of “5123” equals 51.23 DegC.
    ///
    private func compensatedTemperature(_ adc_T: Int32, _ t_fine: inout Int32) -> Int32 {
        let var1: Int32 = ((adc_T >> 3) - (calibration.dig_T1 << 1))*calibration.dig_T2 >> 11
        let var2: Int32 = (((((adc_T >> 4) - calibration.dig_T1)*((adc_T >> 4) - calibration.dig_T1)) >> 12)*calibration.dig_T3) >> 14
        t_fine = var1 + var2
        return (t_fine*5 + 128) >> 8
    }

    /// Calculate the calibrated temperature from a measured temperature using floating point.
    /// Adapted from BME280_compensate_I_double in the BME280 data sheet.
    ///
    /// - Parameters:
    ///   - adc_T: The temperature measurement to adjust.
    ///   - t_fine: The intermediate temperature value used to calculate the calibrated pressure.
    ///
    /// - Returns: Temperature in DegC.
    ///            Output value of “51.23” equals 51.23 DegC.
    ///
    private func compensatedTemperature(_ adc_T: Double, _ t_fine: inout Int32) -> Double {
        let varl = (adc_T/16384.0 - Double(calibration.dig_T1)/1024.0)*Double(calibration.dig_T2)
        let var2 = (adc_T/131072.0 - Double(calibration.dig_T1)/8192.0)*(adc_T/131072.0 - Double(calibration.dig_T1)/8192.0)*Double(calibration.dig_T3)
        t_fine = Int32(varl + var2)
        return (varl + var2)/5120.0
    }

    /// Calculate the calibrated pressure from a measured pressure and intermediate temperature value using 64-bit integers.
    /// Adapted from BME280_compensate_P_int64 in the BME280 data sheet.
    ///
    /// - Parameters:
    ///   - adc_P: The pressure measurement to adjust.
    ///   - t_fine: The intermediate temperature value used to calculate the calibrated pressure.
    ///
    /// - Returns: Pressure in Pa as unsigned 32 bit integer in Q24.8 format (24 integer bits and 8 fractional bits).
    ///            Output value of “24674867” represents 24674867/256 = 96386.2 Pa = 963.862 hPa. Therefore hPa = result/25600.0.
    ///
    private func compensatedPressure(_ adc_P: Int32, _ t_fine: Int32) -> UInt32 {
        var var1: Int64 = Int64(t_fine - 128000)
        var var2: Int64 = var1*var1*Int64(calibration.dig_P6)
        var2 = var2 + ((var1*Int64(calibration.dig_P5)) << 17)
        var2 = var2 + (Int64(calibration.dig_P4) << 35)
        var1 = ((var1*var1*Int64(calibration.dig_P3)) >> 8) + ((var1*Int64(calibration.dig_P2)) << 12)
        var1 = (((0x8000_0000_0000 + var1))*Int64(calibration.dig_P1)) >> 33
        guard var1 != 0 else { return 0 }   // avoid exception caused by division by zero
        var p = Int64(1048576 - adc_P)
        p = (((p << 31) - var2)*3125)/var1
        var1 = (Int64(calibration.dig_P9)*(p >> 13)*(p >> 13)) >> 25
        var2 = (Int64(calibration.dig_P8)*p) >> 19
        p = ((p + var1 + var2) >> 8) + (Int64(calibration.dig_P7) << 4)
        return UInt32(p)
    }

    /// Calculate the calibrated pressure from a measured pressure and intermediate temperature value using floating point.
    /// Adapted from bme280_compensate_P_double() in the BME280 data sheet.
    ///
    /// - Parameters:
    ///   - adc_P: The pressure measurement to adjust.
    ///   - t_fine: The intermediate temperature value used to calculate the calibrated pressure.
    ///
    /// - Returns: Pressure in hPa.
    ///
    private func compensatedPressure(_ adc_P: Double, _ t_fine: Int32) -> Double {
        var var1 = Double(t_fine)/2.0 - 64000.0
        var var2 = var1*var1*Double(calibration.dig_P6)/32768.0
        var2 += var1*Double(calibration.dig_P5)*2.0
        var2 = var2/4.0 + Double(calibration.dig_P4)*65536.0
        var1 = (Double(calibration.dig_P3)*var1*var1/524288.0 + Double(calibration.dig_P2)*var1)/524288.0
        var1 = (1.0 + var1/32768.0)*Double(calibration.dig_P1)
        guard var1 != 0.0 else { return 0.0 }   // avoid exception caused by division by zero
        var p = 1048576.0 - adc_P
        p = (p - var2/4096.0)*6250.0/var1
        var1 = Double(calibration.dig_P9)*p*p/2147483648.0
        var2 = p*Double(calibration.dig_P8)/32768.0
        p += (var1 + var2 + Double(calibration.dig_P7))/16.0
        return p/100.0
    }

    /// Calculate the calibrated humidity from a measured humidity and intermediate temperature value using 32-bit integers.
    /// Adapted from bme280_compensate_H_int32 in the BME280 data sheet.
    ///
    /// - Parameters:
    ///   - adc_H: The humidity measurement to adjust.
    ///   - t_fine: The intermediate temperature value used to calculate the calibrated pressure.
    ///
    /// - Returns: Humidity in %RH as unsigned 32 bit integer in Q22.10 format (22 integer bits and 10 fractional bits).
    ///            Output value of “47445” represents 47445/1024 = 46.333 %RH. Therefore %RH = result/1024.0.
    ///
    private func compensatedHumidity(_ adc_H: Int32, _ t_fine: Int32) -> UInt32 {
        var v_x1_u32r = t_fine - 76800
        v_x1_u32r = ((((adc_H << 14) - (calibration.dig_H4 << 20) - calibration.dig_H5*v_x1_u32r) + 16384) >> 15)*(((((v_x1_u32r*calibration.dig_H6 >> 10)*((v_x1_u32r*calibration.dig_H3 >> 11) + 32768) >> 10) + 2097152)*calibration.dig_H2 + 8192) >> 14)
        v_x1_u32r = v_x1_u32r - (((v_x1_u32r >> 15)*(v_x1_u32r >> 15) >> 7)*calibration.dig_H1 >> 4)
        v_x1_u32r = min(max(0, v_x1_u32r), 419430400)
        return UInt32(v_x1_u32r >> 12)
    }

    /// Calculate the calibrated humidity from a measured humidity and intermediate temperature value using floating point.
    /// Adapted from bme280_compensate_H_double in the BME280 data sheet.
    ///
    /// - Parameters:
    ///   - adc_H: The humidity measurement to adjust.
    ///   - t_fine: The intermediate temperature value used to calculate the calibrated pressure.
    ///
    /// - Returns: Humidity in %RH.
    ///            Output value of “46.332” represents 46.332 %RH.
    ///
    private func compensatedHumidity(_ adc_H: Double, _ t_fine: Int32) -> Double {
        var var_H = Double(t_fine) - 76800.0
        var_H = (adc_H - (Double(calibration.dig_H4)*64.0 + Double(calibration.dig_H5)/16384.0*var_H))*(Double(calibration.dig_H2)/65536.0*(1.0 + Double(calibration.dig_H6)/67108864.0*var_H*(1.0 + Double(calibration.dig_H3)/67108864.0*var_H)))
        var_H *= 1.0 - Double(calibration.dig_H1)*var_H/524288.0
        return min(max(0.0, var_H), 100.0)
    }
}


// MARK: - Extensions

extension BME280 {

    /// The type of all errors thrown by the BME280 module.
    ///
    public enum Failure: Error, CustomStringConvertible {
        case unexpectedChipIdentifier(UInt8)

        public var description: String {
            switch self {
                case .unexpectedChipIdentifier(let identifier):
                    return "Unexpected chip identifier: \(identifier)"
            }
        }
    }

    /// Creates an asynchronous BME280 device sample stream.
    ///
    /// - Parameters:
    ///   - address: The BME280 chip address on the i2c bus.
    ///   - filter: The filter configuration.
    ///   - humiditySampling: The measurement humidity sampling mode.
    ///   - i2cBus: The i2c bus the BME280 chip is connected to.
    ///   - logger: An optional logger for debug level sampling error logging.
    ///   - mode: The measurement mode.
    ///   - pressureSampling: The measurement pressure sampling mode.
    ///   - samplePeriod: The time to wait between samples.
    ///   - samplesToAverage: The number of valid samples to average in each value returned. Must be > 0.
    ///   - standby: The standby duration configuration.
    ///   - temperatureSampling: The measurement temperature sampling mode.
    ///   - terminateOnSamplingError: Specifies if errors encountered while sampling are thrown from the stream, terminating the sampling process.
    ///   - expectedChipID: The identifier expected for the chip, or a negative number to ignore the chip ID. This must match the identifier reported by the chip.
    ///
    /// - Returns: A new asynchronous BME280 sample stream.
    ///
    public static func SampleStream(
        address: Int,
        filter: Filter = .off,
        humiditySampling: OverSampling = .x16,
        i2cBus: I2CBus,
        logger: Logger? = nil,
        mode: Mode = .normal,
        pressureSampling: OverSampling = .x16,
        samplePeriod: Duration = .seconds(2),
        samplesToAverage: Int = 8,
        standby: StandbyDuration = .ms125,
        temperatureSampling: OverSampling = .x16,
        terminateOnSamplingError: Bool = true,
        chip expectedChipID: Int = 0x60
    ) -> AsyncThrowingStream<Sample, Error> {
        precondition(samplesToAverage > 0, "samplesToAverage must be greater than zero")

        return AsyncThrowingStream<Sample, Error> { continuation in
            let task = Task {
                let bme280 = try await BME280(address: address, filter: filter, humiditySampling: humiditySampling, i2cBus: i2cBus, mode: mode, pressureSampling: pressureSampling, standby: standby, temperatureSampling: temperatureSampling, chip: expectedChipID)
                var accumulator = Deque<Sample>(minimumCapacity: samplesToAverage + 1)

                try await Task.sleep(for: .milliseconds(100))   // otherwise humidity isn't initially stable

                while true {
                    do {
                        let sample = try await bme280.measurement()

                        if samplesToAverage == 1 {
                            continuation.yield(sample)
                        } else {
                            accumulator.append(sample)
                            if accumulator.count >= samplesToAverage {
                                if accumulator.count > samplesToAverage { _ = accumulator.popFirst() }
                                let sampleCount = Double(accumulator.count)
                                let sum = accumulator.reduce((0.0, 0.0, 0.0)) { ($0.0 + $1.0, $0.1 + $1.1, $0.2 + $1.2) }
                                continuation.yield((sum.0/sampleCount, sum.1/sampleCount, sum.2/sampleCount, address))
                            }
                        }
                    } catch is CancellationError {
                        logger?.debug("BME280 stream canceled at address: \(address)")
                        continuation.finish()
                        return
                    } catch {
                        logger?.debug("BME280 sampling error: \(error), at address: \(address)")
                        if terminateOnSamplingError {
                            continuation.finish(throwing: error)
                            return
                        }
                        return
                    }

                    try await Task.sleep(for: samplePeriod)
                }
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

//
// Adapted from: https://github.com/adafruit/Adafruit_BME280_Library
//
// Driver for the BME280 humidity, temperature & pressure sensor
//
// These sensors use I2C or SPI to communicate, 2 or 4 pins are required to interface.
//
// Designed specifically to work with the Adafruit BME280 Breakout
// ----> http://www.adafruit.com/products/2652
//
// Adafruit invests time and resources providing this open source code,
// please support Adafruit and open-source hardware by purchasing
// products from Adafruit!
//
// Written by Kevin "KTOWN" Townsend for Adafruit Industries.
// BSD license, all text here must be included in any redistribution.
//
