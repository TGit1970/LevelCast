import AVFoundation
import Foundation

enum PlaybackError: LocalizedError, Equatable {
    /// Connectivity problems — worth retrying automatically.
    case network(String)
    /// The server answered but the file is gone / refused.
    case mediaUnavailable(String)
    /// The file isn't something AVFoundation can decode.
    case unsupportedFormat
    case audioSession(String)
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .network:
            return "Playback stopped because the connection was lost."
        case .mediaUnavailable:
            return "This episode isn't available right now."
        case .unsupportedFormat:
            return "This episode's audio format isn't supported."
        case .audioSession:
            return "The audio system couldn't start. Close other audio apps and try again."
        case .unknown(let m):
            return m.isEmpty ? "Playback failed." : m
        }
    }

    var isRetryable: Bool {
        if case .network = self { return true }
        return false
    }

    /// Classifies an arbitrary error from AVFoundation / URLSession (including nested underlying errors).
    static func from(_ error: Error?) -> PlaybackError {
        guard let error else { return .unknown("Playback failed.") }
        let top = error as NSError

        var current: NSError? = top
        var depth = 0
        while let e = current, depth < 6 {
            if e.domain == NSURLErrorDomain {
                switch e.code {
                case NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                     NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                     NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff, NSURLErrorSecureConnectionFailed:
                    return .network(top.localizedDescription)
                case NSURLErrorFileDoesNotExist, NSURLErrorBadServerResponse, NSURLErrorResourceUnavailable,
                     NSURLErrorNoPermissionsToReadFile, NSURLErrorUserAuthenticationRequired:
                    return .mediaUnavailable(top.localizedDescription)
                default:
                    break
                }
            }
            if e.domain == AVFoundationErrorDomain {
                switch e.code {
                case AVError.Code.fileFormatNotRecognized.rawValue,
                     AVError.Code.failedToParse.rawValue,
                     AVError.Code.decoderNotFound.rawValue:
                    return .unsupportedFormat
                default:
                    break
                }
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return .unknown(top.localizedDescription)
    }
}
