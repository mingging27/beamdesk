import Foundation

/// The layout of `EncodedVideoFrame.payload`: `[parameter set count:1]`, then `[length:2][parameter set]` for each of
/// them, then the compressed picture. Only keyframes carry parameter sets.
public enum VideoPayload {
    public static func header(parameterSets: [Data]) -> Data {
        var out = Data([UInt8(clamping: parameterSets.count)])
        for parameterSet in parameterSets.prefix(Int(UInt8.max)) {
            out.appendBigEndian(UInt16(parameterSet.count))
            out.append(parameterSet)
        }
        return out
    }

    /// Returns nil for a payload that ends before the picture starts, or with an empty parameter set.
    public static func split(_ payload: Data) -> (parameterSets: [Data], picture: Data)? {
        guard let count = payload.first else { return nil }
        var rest = payload.dropFirst()
        var parameterSets: [Data] = []
        for _ in 0..<count {
            guard let length = rest.readBigEndianUInt16(at: 0).map(Int.init), length > 0, rest.count >= 2 + length else { return nil }
            parameterSets.append(Data(rest.dropFirst(2).prefix(length)))
            rest = rest.dropFirst(2 + length)
        }
        return rest.isEmpty ? nil : (parameterSets, rest)
    }
}
