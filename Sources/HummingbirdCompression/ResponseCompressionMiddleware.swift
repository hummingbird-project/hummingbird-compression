//
// This source file is part of the Hummingbird server framework project
// Copyright (c) the Hummingbird authors
//
// See LICENSE.txt for license information
// SPDX-License-Identifier: Apache-2.0
//

public import CompressNIO
public import Hummingbird
import Logging

/// Configuration for ``ResponseCompressionMiddleware``
public struct ResponseCompressionMiddlewareConfiguration: Sendable {
    /// Compression window size
    public var windowSize: Int
    /// Minimum size of response before applying compression
    public var minimumResponseSizeToCompress: Int
    /// Zlib configuration
    public var zlibConfiguration: ZlibConfiguration
    /// Send the compressed output of each write straight away. When false, compressed output
    /// is sent whenever the window fills and when the response ends, which makes fewer writes
    /// for large bodies. A `text/event-stream` response is always sent straight away.
    public var flushAfterEachWrite: Bool

    /// Initialize ResponseCompressionMiddlewareConfiguration
    /// - Parameters:
    ///   - windowSize: Compression window size
    ///   - minimumResponseSizeToCompress: Minimum size of response before applying compression
    ///   - zlibConfiguration: zlib compression level, memory level and window size. A stream
    ///     of small chunks, like server-sent events, compresses about as well with a small
    ///     zlib window and keeps far less memory per response.
    ///   - flushAfterEachWrite: Send the compressed output of each write straight away. A
    ///     `text/event-stream` response is always sent straight away.
    public init(
        windowSize: Int = 32768,
        minimumResponseSizeToCompress: Int = 1024,
        zlibConfiguration: ZlibConfiguration = .init(),
        flushAfterEachWrite: Bool = false
    ) {
        self.windowSize = windowSize
        self.minimumResponseSizeToCompress = minimumResponseSizeToCompress
        self.zlibConfiguration = zlibConfiguration
        self.flushAfterEachWrite = flushAfterEachWrite
    }
}

/// Middleware for compressing response bodies
///
/// If the accept-encoding header in request is set to gzip or deflate and the response body
/// is of at least a minimum size then the middleware will return a response with a compressed
/// version of the response body that it received.
public struct ResponseCompressionMiddleware<Context: RequestContext>: RouterMiddleware {
    /// Middleware configuration
    let configuration: ResponseCompressionMiddlewareConfiguration

    /// Initialize ResponseCompressionMiddleware
    /// - Parameter configuration: Middleware configuration
    public init(configuration: ResponseCompressionMiddlewareConfiguration) {
        self.configuration = configuration
    }

    /// Initialize ResponseCompressionMiddleware
    /// - Parameters:
    ///   - windowSize: Compression window size
    ///   - minimumResponseSizeToCompress: Minimum size of response before applying compression
    ///   - zlibCompressionLevel: zlib compression level.
    ///   - zlibMemoryLevel: Amount of memory to allocated for compression state.
    public init(
        windowSize: Int = 32768,
        minimumResponseSizeToCompress: Int = 1024,
        zlibCompressionLevel: ZlibConfiguration.CompressionLevel = .defaultCompressionLevel,
        zlibMemoryLevel: ZlibConfiguration.MemoryLevel = .defaultMemoryLevel
    ) {
        self.init(
            configuration: .init(
                windowSize: windowSize,
                minimumResponseSizeToCompress: minimumResponseSizeToCompress,
                zlibConfiguration: .init(compressionLevel: zlibCompressionLevel, memoryLevel: zlibMemoryLevel)
            )
        )
    }

    public func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        let response = try await next(request, context)
        // if content length is less than the minimum content length require before compression is applied then
        // just return the response now
        if let contentLength = response.body.contentLength {
            guard contentLength > self.configuration.minimumResponseSizeToCompress else {
                return response
            }
        }
        guard let (algorithm, name) = self.compressionAlgorithm(from: request.headers[values: .acceptEncoding]) else {
            return response
        }
        var editedResponse = response
        editedResponse.headers[values: .contentEncoding].append(name)
        editedResponse.headers[.contentLength] = nil
        // No Transfer-Encoding: HTTP/1.1 sends a body without a content length as chunked
        // anyway, and HTTP/2 forbids the header.
        editedResponse.body = .init { writer in
            let compressWriter = try writer.compressed(
                algorithm: algorithm,
                configuration: self.configuration.zlibConfiguration,
                windowSize: self.configuration.windowSize,
                flush: self.flush(for: response),
                logger: context.logger
            )
            try await response.body.write(compressWriter)
        }
        return editedResponse
    }

    /// How to flush the compressed output of a response. Server-sent events have to reach the
    /// client as they are written, so an event stream is always sync flushed.
    func flush(for response: Response) -> CompressNIOFlush {
        if self.configuration.flushAfterEachWrite {
            return .sync
        }
        if let contentType = response.headers[.contentType], let mediaType = MediaType(from: contentType),
            mediaType.isType(MediaType(type: .text, subType: "event-stream"))
        {
            return .sync
        }
        return .no
    }

    /// Given a header value, extracts the q value if there is one present. If one is not present,
    /// returns the default q value, 1.0.
    private func qValueFromHeader(_ text: some StringProtocol) -> Float {
        let headerParts = text.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        guard headerParts.count > 1 && headerParts[1].count > 0 else {
            return 1
        }

        // We have a Q value.
        let qValue = Float(headerParts[1].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[1]) ?? 0
        if qValue < 0 || qValue > 1 || qValue.isNaN {
            return 0
        }
        return qValue
    }

    /// Determines the compression algorithm to use for the next response.
    private func compressionAlgorithm(from acceptContentHeaders: [some StringProtocol]) -> (algorithm: ZlibAlgorithm, name: String)? {
        var gzipQValue: Float = -1
        var deflateQValue: Float = -1
        var anyQValue: Float = -1

        for acceptHeader in acceptContentHeaders {
            if acceptHeader.hasPrefix("gzip") || acceptHeader.hasPrefix("x-gzip") {
                gzipQValue = self.qValueFromHeader(acceptHeader)
            } else if acceptHeader.hasPrefix("deflate") {
                deflateQValue = self.qValueFromHeader(acceptHeader)
            } else if acceptHeader.hasPrefix("*") {
                anyQValue = self.qValueFromHeader(acceptHeader)
            }
        }

        if gzipQValue > 0 || deflateQValue > 0 {
            if gzipQValue > deflateQValue {
                return (algorithm: .gzip, name: "gzip")
            } else {
                return (algorithm: .zlib, name: "deflate")
            }
        } else if anyQValue > 0 {
            // Though gzip is usually less well compressed than deflate, it has slightly
            // wider support because it's unabiguous. We therefore default to that unless
            // the client has expressed a preference.
            return (algorithm: .gzip, name: "gzip")
        }

        return nil
    }
}
