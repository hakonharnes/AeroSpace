import Foundation

public struct CenterFloatingCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .centerFloating,
        help: center_floating_help_generated,
        flags: [
            "--width": singleValueSubArgParser(\.width, "<size>", parseLength),
            "--height": singleValueSubArgParser(\.height, "<size>", parseLength),
            "--aspect-ratio": singleValueSubArgParser(\.aspectRatio, "<width>:<height>", parseAspectRatio),
            "--window-id": windowIdSubArgParser(),
        ],
        posArgs: [],
    )

    public var width: Length? = nil
    public var height: Length? = nil
    /// width / height
    public var aspectRatio: Double? = nil

    public enum Length: Equatable, Sendable {
        case points(Double)
        case percent(Double)

        public func resolve(_ available: Double) -> Double {
            switch self {
                case .points(let it): it
                case .percent(let it): available * it / 100
            }
        }
    }
}

func parseCenterFloatingCmdArgs(_ args: StrArrSlice) -> ParsedCmd<CenterFloatingCmdArgs> {
    parseSpecificCmdArgs(CenterFloatingCmdArgs(rawArgs: args), args)
        .filter("--aspect-ratio requires either --width or --height, but not both") {
            ($0.aspectRatio != nil).implies(($0.width != nil) != ($0.height != nil))
        }
}

private func parseLength(_ raw: String) -> ResOrStr<CenterFloatingCmdArgs.Length> {
    let isPercent = raw.hasSuffix("%")
    guard let number = parsePositiveNumber(isPercent ? String(raw.dropLast()) : raw), !isPercent || number <= 100 else {
        return .failure("Expected a number of points (e.g. 900) or a percentage of the monitor (e.g. 80%)")
    }
    return .success(isPercent ? .percent(number) : .points(number))
}

private func parseAspectRatio(_ raw: String) -> ResOrStr<Double> {
    let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map { parsePositiveNumber(String($0)) }
    guard parts.count == 2, let width = parts[0], let height = parts[1] else {
        return .failure("Expected <width>:<height> (e.g. 4:3)")
    }
    return .success(width / height)
}

private func parsePositiveNumber(_ raw: String) -> Double? {
    // Double.init accepts "inf", "nan", "0x10" and "1e3", too
    guard raw.allSatisfy({ $0.isASCII && $0.isNumber || $0 == "." }), let number = Double(raw), number > 0 else { return nil }
    return number
}
