import Foundation

/// Request handler for the public traffic port: routes to a project and dispatches to the
/// static, function or proxy handler for that project.
nonisolated final class EdgeService: @unchecked Sendable {
    typealias ProjectHandler = @Sendable (HTTPRequest, ActiveDeployment, Router.Match) async -> HTTPResponse

    private let store: DeployStore
    private let settings: SettingsStore
    private let lock = NSLock()
    private var functionHandler: ProjectHandler?
    private var proxyHandler: ProjectHandler?

    init(store: DeployStore, settings: SettingsStore) {
        self.store = store
        self.settings = settings
    }

    func setFunctionHandler(_ handler: ProjectHandler?) {
        lock.withLock { functionHandler = handler }
    }

    func setProxyHandler(_ handler: ProjectHandler?) {
        lock.withLock { proxyHandler = handler }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        if request.method == "OPTIONS" && request.target == "*" {
            return HTTPResponse(status: 204, headers: HTTPHeaders([("Allow", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS")]))
        }
        if request.headers.tokens("Connection").contains("upgrade") || request.headers.contains("Upgrade") {
            return .error(501, "Protocol upgrades (WebSocket) are not supported yet")
        }

        let active = store.allActive()
        let router = Router(
            domains: active.mapValues { $0.manifest.domains ?? [] },
            defaultProject: settings.settings.defaultProject
        )
        guard let match = router.resolve(host: request.host, path: request.path, query: request.queryString),
              let deployment = active[match.project] else {
            return active.isEmpty ? Self.welcomePage() : .error(404, "No project matches this host or path")
        }
        if let redirect = match.redirect {
            var response = HTTPResponse(status: 301)
            response.headers["Location"] = redirect
            return response
        }

        let manifest = deployment.manifest
        let (functions, proxy) = lock.withLock { (functionHandler, proxyHandler) }

        if manifest.proxy != nil {
            guard let proxy else { return .error(501, "Proxy support is not available") }
            return await proxy(request, deployment, match)
        }

        if manifest.functions != nil, Self.path(match.path, isUnder: manifest.functionRoute) {
            guard let functions else { return .error(501, "Function runtime is not available") }
            return await functions(request, deployment, match)
        }

        if let staticRoot = deployment.staticRoot {
            let handler = StaticFileHandler(spa: manifest.spa ?? false, cleanURLs: manifest.cleanURLs ?? true)
            var response = handler.handle(request, root: staticRoot, path: match.path)
            // Keep redirects inside the mount prefix (e.g. /site/docs → /site/docs/).
            if !match.mountPrefix.isEmpty, let location = response.headers["Location"], location.hasPrefix("/") {
                response.headers["Location"] = match.mountPrefix + location
            }
            return response
        }
        return .error(404)
    }

    /// `/api` matches `/api` and `/api/x` but not `/apix`. `/` matches everything.
    static func path(_ path: String, isUnder route: String) -> Bool {
        if route == "/" { return true }
        let base = route.hasSuffix("/") ? String(route.dropLast()) : route
        return path == base || path.hasPrefix(base + "/")
    }

    private static func welcomePage() -> HTTPResponse {
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Pocket Server</title>
        <style>body{font-family:-apple-system,system-ui,sans-serif;max-width:40rem;margin:4rem auto;padding:0 1rem;line-height:1.5}
        code,pre{background:#f2f2f7;border-radius:6px;padding:.1rem .3rem}pre{padding:1rem;overflow:auto}</style></head>
        <body><h1>Pocket Server is running</h1>
        <p>No project has been deployed yet. Zip your site and upload it to the management port:</p>
        <pre>curl -H "Authorization: Bearer $TOKEN" \\
             --data-binary @site.zip \\
             "http://&lt;iphone-ip&gt;:9000/deploy?name=site"</pre>
        <p>The token is shown in the Pocket Server app.</p></body></html>
        """
        return HTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
    }
}
