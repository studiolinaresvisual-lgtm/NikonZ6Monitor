import CoreGraphics
import Foundation
import ImageIO

// MARK: - Códigos PTP de Nikon Z6 II (ISO 15740 + Extensiones Serie Z)

enum NikonPTPOpcode: UInt16 {
    case getDeviceInfo = 0x1001
    case getDevicePropDesc = 0x1014
    case getDevicePropValue = 0x1015
    case setDevicePropValue = 0x1016

    // Extensiones propietarias de Nikon para control anfitrión, Live View, AF táctil, Foto y Video
    case afDrive = 0x90C1
    case changeCameraMode = 0x90C2       // Param1: 0 = Camera Mode, 1 = Host Mode (control desde iPhone)
    case deviceReady = 0x90C8
    case startLiveView = 0x9201
    case endLiveView = 0x9202
    case getLiveViewImage = 0x9203
    case changeAfArea = 0x9205
    case afDriveCancel = 0x9206
    case initiateCaptureRecInMedia = 0x9207
    case startMovieRecInCard = 0x920A
    case endMovieRec = 0x920B
}

enum NikonPTPProperty: UInt32, CaseIterable, Identifiable {
    // Propiedades de Foto (ISO 15740 + Nikon)
    case whiteBalance = 0x5005
    case fNumber = 0x5007
    case exposureIndexISO = 0x500F
    case exposureBias = 0x5010
    case shutterSpeed = 0xD100

    // Propiedades de Video (Nikon Serie Z / DSLR en modo Movie)
    case movieShutterSpeed = 0xD1A8
    case movieFNumber = 0xD1A9
    case movieISO = 0xD1AA
    case movieExposureBias = 0xD1AB

    // Estado, almacenamiento y tamaño Live View
    case recordingMedia = 0xD10B         // 0 = Tarjeta (Card), 1 = SDRAM, 2 = Tarjeta + SDRAM
    case liveViewStatus = 0xD1A2
    case liveViewSelector = 0xD1A6       // 0 = Foto, 1 = Video
    case liveViewImageSize = 0xD1AC      // 1 = VGA, 2 = XGA (~1024x680)

    var id: UInt32 { rawValue }

    var shortTitle: String {
        switch self {
        case .exposureIndexISO, .movieISO: return "ISO"
        case .fNumber, .movieFNumber: return "F/"
        case .shutterSpeed, .movieShutterSpeed: return "VEL"
        case .exposureBias, .movieExposureBias: return "EV"
        case .whiteBalance: return "WB"
        case .liveViewImageSize: return "LV"
        case .liveViewStatus: return "LVS"
        case .liveViewSelector: return "MODO"
        case .recordingMedia: return "MEDIA"
        }
    }
}

/// Controles lógicos de exposición unificados (la app elige automáticamente el código Foto o Video de la Z6 II).
enum ExposureControl: String, CaseIterable, Identifiable {
    case shutter
    case aperture
    case iso
    case ev
    case whiteBalance

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .shutter: return "VEL"
        case .aperture: return "F/"
        case .iso: return "ISO"
        case .ev: return "EV"
        case .whiteBalance: return "WB"
        }
    }

    func preferredProperty(isMovieMode: Bool) -> NikonPTPProperty {
        switch self {
        case .shutter: return isMovieMode ? .movieShutterSpeed : .shutterSpeed
        case .aperture: return isMovieMode ? .movieFNumber : .fNumber
        case .iso: return isMovieMode ? .movieISO : .exposureIndexISO
        case .ev: return isMovieMode ? .movieExposureBias : .exposureBias
        case .whiteBalance: return .whiteBalance
        }
    }

    func fallbackProperty(isMovieMode: Bool) -> NikonPTPProperty? {
        switch self {
        case .shutter: return isMovieMode ? .shutterSpeed : .movieShutterSpeed
        case .aperture: return isMovieMode ? .fNumber : .movieFNumber
        case .iso: return isMovieMode ? .exposureIndexISO : .movieISO
        case .ev: return isMovieMode ? .exposureBias : .movieExposureBias
        case .whiteBalance: return nil
        }
    }
}

enum PTPResponseCode: UInt16 {
    case ok = 0x2001
    case generalError = 0x2002
    case operationNotSupported = 0x2005
    case parameterNotSupported = 0x2006
    case accessDenied = 0x200F
    case deviceBusy = 0x2019
    case invalidDevicePropFormat = 0x201B
    case invalidDevicePropValue = 0x201C
    case nikonLiveViewNotStarted = 0xA004

    var description: String {
        switch self {
        case .ok: return "OK (0x2001)"
        case .generalError: return "Error general (0x2002)"
        case .operationNotSupported: return "Operación no soportada (0x2005)"
        case .parameterNotSupported: return "Parámetro no soportado (0x2006)"
        case .accessDenied: return "Acceso denegado (0x200F)"
        case .deviceBusy: return "Cámara ocupada (0x2019)"
        case .invalidDevicePropFormat: return "Formato inválido (0x201B)"
        case .invalidDevicePropValue: return "Valor inválido (0x201C)"
        case .nikonLiveViewNotStarted: return "Live View no iniciado (0xA004)"
        }
    }
}

// MARK: - Tipos de datos PTP (ISO 15740) y Descriptor de Propiedades

enum PTPDataType: UInt16 {
    case int8 = 0x0001
    case uint8 = 0x0002
    case int16 = 0x0003
    case uint16 = 0x0004
    case int32 = 0x0005
    case uint32 = 0x0006

    var byteWidth: Int {
        switch self {
        case .int8, .uint8: return 1
        case .int16, .uint16: return 2
        case .int32, .uint32: return 4
        }
    }

    func encode(_ value: Int64) -> Data {
        var data = Data(capacity: byteWidth)
        switch self {
        case .int8:
            var v = Int8(clamping: value)
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        case .uint8:
            var v = UInt8(clamping: value)
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        case .int16:
            var v = Int16(clamping: value).littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        case .uint16:
            var v = UInt16(clamping: value).littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        case .int32:
            var v = Int32(clamping: value).littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        case .uint32:
            var v = UInt32(clamping: value).littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        return data
    }
}

struct CameraPropertyState: Equatable {
    let property: NikonPTPProperty
    let dataType: PTPDataType
    let isWritable: Bool
    let currentValue: Int64
    let supportedValues: [Int64]

    var formattedCurrent: String {
        PTPValueFormatter.format(property: property, rawValue: currentValue)
    }
}

enum PTPDevicePropDescParser {
    static func parse(property: NikonPTPProperty, data: Data) -> CameraPropertyState? {
        guard data.count >= 6 else { return nil }
        var offset = 0

        guard let _ = readUInt16(data, offset: &offset),
              let rawType = readUInt16(data, offset: &offset),
              let dataType = PTPDataType(rawValue: rawType),
              let getSet = readUInt8(data, offset: &offset) else {
            return nil
        }

        guard readTypedInt(data, type: dataType, offset: &offset) != nil,
              let current = readTypedInt(data, type: dataType, offset: &offset) else {
            return nil
        }

        var supported: [Int64] = []
        if let formFlag = readUInt8(data, offset: &offset) {
            if formFlag == 0x01 {
                if let minVal = readTypedInt(data, type: dataType, offset: &offset),
                   let maxVal = readTypedInt(data, type: dataType, offset: &offset),
                   let step = readTypedInt(data, type: dataType, offset: &offset),
                   step > 0 {
                    var v = minVal
                    var guardCount = 0
                    while v <= maxVal && guardCount < 120 {
                        supported.append(v)
                        v += step
                        guardCount += 1
                    }
                }
            } else if formFlag == 0x02 {
                if let count = readUInt16(data, offset: &offset) {
                    supported.reserveCapacity(Int(count))
                    for _ in 0..<Int(count) {
                        if let val = readTypedInt(data, type: dataType, offset: &offset) {
                            supported.append(val)
                        }
                    }
                }
            }
        }

        if supported.isEmpty {
            supported = [current]
        }

        return CameraPropertyState(
            property: property,
            dataType: dataType,
            isWritable: getSet == 0x01,
            currentValue: current,
            supportedValues: supported
        )
    }

    private static func readUInt8(_ data: Data, offset: inout Int) -> UInt8? {
        guard offset + 1 <= data.count else { return nil }
        let v = data[offset]
        offset += 1
        return v
    }

    private static func readUInt16(_ data: Data, offset: inout Int) -> UInt16? {
        guard offset + 2 <= data.count else { return nil }
        let v = UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        offset += 2
        return v
    }

    private static func readUInt32(_ data: Data, offset: inout Int) -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        offset += 4
        return b0 | b1 | b2 | b3
    }

    private static func readTypedInt(_ data: Data, type: PTPDataType, offset: inout Int) -> Int64? {
        switch type {
        case .int8:
            guard let u = readUInt8(data, offset: &offset) else { return nil }
            return Int64(Int8(bitPattern: u))
        case .uint8:
            guard let u = readUInt8(data, offset: &offset) else { return nil }
            return Int64(u)
        case .int16:
            guard let u = readUInt16(data, offset: &offset) else { return nil }
            return Int64(Int16(bitPattern: u))
        case .uint16:
            guard let u = readUInt16(data, offset: &offset) else { return nil }
            return Int64(u)
        case .int32:
            guard let u = readUInt32(data, offset: &offset) else { return nil }
            return Int64(Int32(bitPattern: u))
        case .uint32:
            guard let u = readUInt32(data, offset: &offset) else { return nil }
            return Int64(u)
        }
    }
}

enum PTPValueFormatter {
    static func format(property: NikonPTPProperty, rawValue: Int64) -> String {
        switch property {
        case .exposureIndexISO, .movieISO:
            return "\(rawValue)"

        case .fNumber, .movieFNumber:
            let f = Double(rawValue) / 100.0
            if f.truncatingRemainder(dividingBy: 1.0) == 0 {
                return String(format: "f/%.0f", f)
            }
            return String(format: "f/%.1f", f)

        case .shutterSpeed, .movieShutterSpeed:
            let u32 = UInt32(truncatingIfNeeded: rawValue)
            if u32 == 0xFFFFFFFF { return "BULB" }
            if u32 == 0xFFFFFFFD { return "TIME" }
            let num = (u32 >> 16) & 0xFFFF
            let den = u32 & 0xFFFF
            if num == 0 || den == 0 { return "—" }
            if num == 1 && den > 1 {
                return "1/\(den)"
            }
            let seconds = Double(num) / Double(den)
            if seconds >= 1.0 {
                return seconds.truncatingRemainder(dividingBy: 1.0) == 0
                    ? String(format: "%.0f\"", seconds)
                    : String(format: "%.1f\"", seconds)
            }
            return "1/\(Int(round(1.0 / seconds)))"

        case .exposureBias, .movieExposureBias:
            let ev = Double(rawValue) / 1000.0
            if abs(ev) < 0.05 { return "0.0" }
            return String(format: "%+.1f", ev)

        case .whiteBalance:
            switch rawValue {
            case 2: return "Auto"
            case 4: return "Luz día"
            case 5: return "Fluores."
            case 6: return "Tungst."
            case 7: return "Flash"
            case 0x8010: return "Nublado"
            case 0x8011: return "Sombra"
            case 0x8012: return "Kelvin"
            case 0x8013: return "Pre"
            default: return "WB \(rawValue)"
            }

        default:
            return "\(rawValue)"
        }
    }
}

// MARK: - Constructor de paquetes PTP (Little-Endian)

struct PTPCommandBuilder {
    static func makeCommand(
        opcode: NikonPTPOpcode,
        transactionID: UInt32,
        parameters: [UInt32] = []
    ) -> Data {
        let totalLength = UInt32(12 + (parameters.count * 4))
        var data = Data(capacity: Int(totalLength))

        appendLittleEndian(totalLength, to: &data)
        appendLittleEndian(UInt16(0x0001), to: &data)
        appendLittleEndian(opcode.rawValue, to: &data)
        appendLittleEndian(transactionID, to: &data)

        for param in parameters {
            appendLittleEndian(param, to: &data)
        }

        return data
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Parser de respuesta PTP, Cabecera Live View y Extracción JPEG

struct PTPResponseParser {
    static func separateResponseAndPayload(first: Data, second: Data) -> (responseCode: UInt16?, payload: Data) {
        if let code = parseResponseCode(from: first), first.count <= 32, second.count > first.count {
            return (code, second)
        }
        if let code = parseResponseCode(from: second), second.count <= 32 {
            return (code, first)
        }
        if let code = parseResponseCode(from: first) {
            return (code, second)
        }
        return (nil, first.count >= second.count ? first : second)
    }

    static func parseResponseCode(from data: Data) -> UInt16? {
        guard data.count >= 12 else { return nil }
        let containerType = UInt16(data[4]) | (UInt16(data[5]) << 8)
        guard containerType == 0x0003 else { return nil }
        return UInt16(data[6]) | (UInt16(data[7]) << 8)
    }
}

struct NikonLiveViewHeader {
    let sensorWidth: Int
    let sensorHeight: Int
    let jpegData: Data
}

struct LiveViewFrameExtractor {
    static func extractFrame(from rawPayload: Data) -> NikonLiveViewHeader? {
        let count = rawPayload.count
        guard count > 64 else { return nil }

        var sensorW = 6048
        var sensorH = 4032

        if count >= 20 {
            let wBE = (Int(rawPayload[16]) << 8) | Int(rawPayload[17])
            let hBE = (Int(rawPayload[18]) << 8) | Int(rawPayload[19])
            if (1000...10000).contains(wBE) && (600...8000).contains(hBE) {
                sensorW = wBE
                sensorH = hBE
            } else {
                let wAlt = (Int(rawPayload[0]) << 8) | Int(rawPayload[1])
                let hAlt = (Int(rawPayload[2]) << 8) | Int(rawPayload[3])
                if (1000...10000).contains(wAlt) && (600...8000).contains(hAlt) {
                    sensorW = wAlt
                    sensorH = hAlt
                }
            }
        }

        var startIndex: Int?
        rawPayload.withUnsafeBytes { buffer in
            guard let bytes = buffer.bindMemory(to: UInt8.self).baseAddress else { return }
            let searchLimit = min(count - 1, 1024)
            var i = 0
            while i < searchLimit {
                if bytes[i] == 0xFF && bytes[i + 1] == 0xD8 {
                    startIndex = i
                    break
                }
                i += 1
            }
        }

        guard let start = startIndex else { return nil }
        return NikonLiveViewHeader(
            sensorWidth: sensorW,
            sensorHeight: sensorH,
            jpegData: rawPayload.subdata(in: start..<count)
        )
    }

    static func decodeCGImage(from jpegData: Data) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, options as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }
}
