import CoreGraphics
import Vision

/// 用系统 Vision 在本地识别二维码 / 条形码，返回内容字符串。
/// 只在内存里跑，不联网、不写文件、不改原图。
public enum BarcodeDetector {
    /// 只认常见的码制；顺序按「二维码优先」，方便界面先展示最有用的内容。
    private static let symbologies: [VNBarcodeSymbology] = [
        .qr, .aztec, .dataMatrix, .pdf417, .code128, .code39, .ean13, .ean8, .upce, .itf14,
    ]

    /// 识别一张图里的所有码，同一内容只留一次。
    public static func payloads(in image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = symbologies

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        var seen = Set<String>()
        var out: [String] = []
        for observation in request.results ?? [] {
            guard let raw = observation.payloadStringValue else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            out.append(value)
        }
        return out
    }
}
