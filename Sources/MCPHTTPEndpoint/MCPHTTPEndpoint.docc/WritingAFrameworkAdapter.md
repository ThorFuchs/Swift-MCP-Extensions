# Writing a framework adapter

Serve an endpoint from an HTTP framework other than Hummingbird.

## Overview

An adapter does three things for every request to the MCP path:

1. Convert the framework's request to the SDK's `HTTPRequest`. Pass the
   header field lines as received, with `HTTPRequest(method:headerFields:body:path:)`,
   so the SDK can refuse a repeated MCP header. Collect the body up to a limit
   and answer larger bodies with `413` without calling the endpoint.
2. Call ``MCPHTTPEndpoint/MCPHTTPEndpoint/handle(_:)``.
3. Write the `HTTPResponse` back: its status, its headers, and its body.
   A `.stream` body is a server-sent event stream; write each chunk as it
   arrives and flush it. When the client goes away, cancel the task that reads
   the stream, so the session's in-flight count drops and the idle timeout can
   close it.

Route `POST`, `GET` and `DELETE` on the path to the endpoint. Call
``MCPHTTPEndpoint/MCPHTTPEndpoint/start()`` before the server accepts requests
and ``MCPHTTPEndpoint/MCPHTTPEndpoint/stop()`` when it shuts down.

```swift
func respond(to frameworkRequest: FrameworkRequest) async throws -> FrameworkResponse {
    guard let body = try await frameworkRequest.collectBody(upTo: 4 << 20) else {
        return FrameworkResponse(status: 413)
    }
    let request = HTTPRequest(
        method: frameworkRequest.method,
        headerFields: frameworkRequest.headerFieldLines,
        body: body.isEmpty ? nil : body,
        path: frameworkRequest.path)
    let response = await endpoint.handle(request)
    return FrameworkResponse(status: response.statusCode, headers: response.headers,
                             streaming: response.body)  // write .stream chunks as they arrive
}
```

`MCPHummingbird` is a complete adapter to read alongside this article: its
internal `MCPHummingbirdBridge` converts requests and responses, and its connection
watcher ends a stream as soon as the client's side of the connection closes.
