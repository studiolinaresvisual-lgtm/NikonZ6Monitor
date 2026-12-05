import CoreGraphics
import Foundation
import ImageIO

// MARK: - Códigos PTP de Nikon Z6 II (ISO 15740 + Extensiones Nikon)

enum NikonPTPOpcode: UInt16 {
    case getDeviceInfo = 0x1001
    case getDevicePropDesc = 0x1014
    case getDevicePropValue = 0x1015
    case setDevicePropValue = 0x1016

    // Extensiones propietarias de Nikon para Live View y control
    case afDrive = 0x90C1
    case deviceReady = 0x90C8
    case startLiveView = 0x9201
    case endLiveView = 0x9202
    case getLiveViewImage = 0x9203
    case initiateCaptureRecInMedia = 0x9207
}

enum NikonPTPProperty: UInt32 {
    case liveViewStatus = 0xD1A2
    case liveViewSelector = 0xD1A6   // 0 = Foto, 1 = Video
    case liveViewImageSize = 0xD1AC  // 1 = VGA, 2 = XGA (~1024x680)
}

enum PTPResponseCode: UInt16 {
    case ok = 0x2001
    case generalError = 0x2002
    case operationNotSupported = 0x2005
    case parameterNotSupported = 0x2006
    case accessDenied = 0x200F
    case deviceBusy = 0x2019
    case nikonLiveViewNotStarted = 0xA004

    var description: String {
        switch self {
        case .ok: return "OK (0x2001)"
        case .generalError: return "Error general (0x2002)"
        case .operationNotSupported: return "Operación no soportada (0x2005)"
        case .parameterNotSupported: return "Parámetro no soportado (0x2006)"
        case .accessDenied: return "Acceso denegado (0x200F)"
        case .deviceBusy: return "Cámara ocupada (0x2019)"
        case .nikonLiveViewNotStarted: return "Live View no iniciado (0xA004)"
        }
    }
}

// MARK: - Constructor de paquetes PTP (Little-Endian)

struct PTPCommandBuilder {
    /// Construye un bloque PTP Operation Request estándar para ImageCaptureCore:
    /// [Length (4B)] [Type=0x0001 (2B)] [OpCode (2B)] [TransactionID (4B)] [Params (4B c/u)]
    static func makeCommand(
        opcode: NikonPTPOpcode,
        transactionID: UInt32,
        parameters: [UInt32] = []
    ) -> Data {
        let totalLength = UInt32(12 + (parameters.count * 4))
        var data = Data(capacity: Int(totalLength))

        appendLittleEndian(totalLength, to: &data)
        appendLittleEndian(UInt16(0x0001), to: &data) // Container Type: Command Block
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

// MARK: - Parser de respuesta PTP y extracción rápida de JPEG

struct PTPResponseParser {
    /// Identifica cuál de los dos buffers devueltos por `requestSendPTPCommand`
    /// corresponde al bloque de respuesta PTP (type == 0x0003) y cuál al payload.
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
        // Fallback: el buffer más grande suele ser el payload (imagen JPEG).
        return (nil, first.count >= second.count ? first : second)
    }

    /// Lee el código de respuesta (bytes 6..7) de un contenedor PTP Response Block (type == 0x0003).
    static func parseResponseCode(from data: Data) -> UInt16? {
        guard data.count >= 12 else { return nil }
        let containerType = UInt16(data[4]) | (UInt16(data[5]) << 8)
        guard containerType == 0x0003 else { return nil }
        return UInt16(data[6]) | (UInt16(data[7]) << 8)
    }
}

struct LiveViewFrameExtractor {
    /// Extrae los bytes JPEG puros saltando la cabecera propietaria de Nikon (~384 bytes en serie Z)
    /// buscando el marcador universal Start-Of-Image (0xFF 0xD8).
    static func extractJPEGData(from rawPayload: Data) -> Data? {
        let count = rawPayload.count
        guard count > 64 else { return nil }

        // En Nikon Z6 II la cabecera suele medir 384 bytes (o 128/376 en otros modelos).
        // Buscamos el primer marcador 0xFF 0xD8 de forma eficiente.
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
        return rawPayload.subdata(in: start..<count)
    }

    /// Decodifica el JPEG directamente a `CGImage` fuera del hilo principal para mínima latencia.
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
