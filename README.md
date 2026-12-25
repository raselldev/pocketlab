<p align="center">
  <img src="design/app-icon-1024.png" width="112" alt="PocketLab app icon">
</p>

<h1 align="center">PocketLab</h1>

<p align="center">Turn an iPhone into a small web server. Push to GitHub, and the phone deploys it.</p>

PocketLab started with an iPhone X that was sitting unused. It runs static sites and
serverless-style functions on an iPhone, with versioned deployments, rollback, logs and a live
dashboard. The HTTP server is written in Swift on Network.framework.

It is meant for experiments and homelabs. iOS suspends apps in the background, so the server
runs only while PocketLab is open on screen.

## Screens

| Server | Running hot | Stopped | Pair a computer |
|:---:|:---:|:---:|:---:|
| <img src="design/screens/server-running.png" width="190" alt="Server screen with live request rate"> | <img src="design/screens/server-hot.png" width="190" alt="Server screen while the phone is hot"> | <img src="design/screens/server-stopped.png" width="190" alt="Server screen while stopped"> | <img src="design/screens/pair-computer.png" width="190" alt="Pairing code"> |

| Projects | Project detail | Logs | Settings |
|:---:|:---:|:---:|:---:|
| <img src="design/screens/projects.png" width="190" alt="Project list"> | <img src="design/screens/project-detail.png" width="190" alt="Deployments with rollback"> | <img src="design/screens/logs.png" width="190" alt="Access log"> | <img src="design/screens/settings.png" width="190" alt="Settings"> |

These are the designs from [`design/pocket-server.pen`](design/pocket-server.pen), so the numbers
in them are examples. The app may differ in details.

## What it runs

- **Static sites**, with clean URLs, ETags and an optional single-page app fallback
- **JavaScript functions** in JavaScriptCore, written like Workers: `export default { fetch(request, env) }`
- **WebAssembly functions** (WASI) in wasm3, for example from Go or Rust
- **Reverse proxy** to another service on your network

Around that:

- Deploys from GitHub releases or from the `pocket` CLI, with the last 5 versions kept for rollback
- Environment variables, with secrets stored in the Keychain
- Routing by hostname or by path (`http://<ip>:8080/<project>/`)
- Fewer connections when the phone gets hot, none when it is critical
- Optional HTTPS with your own certificate, and a public tunnel through a [relay](relay/relay.mjs) you host

## Get started

You need a Mac with Xcode 27 and an iPhone on iOS 16 or later.

1. Open `pocketlab.xcodeproj`, select your own team and bundle identifier under Signing & Capabilities, and run the app on your iPhone.
2. Allow local network access when iOS asks. The Server tab shows the phone's address.
3. Deploy something, in either of these ways.

### Deploy from GitHub

1. In the app, open **Projects > Deploy from GitHub** and copy the workflow file.
2. Commit it to your repository as `.github/workflows/pocket-release.yml`. The same file is in [`templates/github`](templates/github/pocket-release.yml). Each push to `main` or `master` then builds a release containing `pocket.zip`.
3. When the first run has finished, enter `owner/repository` in the app and tap **Deploy**.

The phone checks for new releases every 5 minutes by default. It only makes outgoing requests, so
this works behind NAT. Private repositories need a fine-grained token with read-only Contents access.

Try it with [pocketlab-sample-publish-nodejs](https://github.com/raselldev/pocketlab-sample-publish-nodejs).

### Deploy from your computer

```bash
cd cli && swift build -c release
cp .build/release/pocket /usr/local/bin/   # may need sudo

pocket login                               # enter the code from Server > Pair a computer
pocket deploy ./my-app
```

Run `pocket` without arguments to see every command, including `rollback`, `logs` and `env`.

## Project format

A folder without a manifest is served as a static site. Add `manifest.json` for anything else:

```json
{
  "static": "public",
  "functions": { "runtime": "js", "entry": "api/index.js", "route": "/api" }
}
```

```js
// api/index.js
export default {
  async fetch(request, env) {
    return Response.json({ message: "Hello from an iPhone" });
  },
};
```

Functions run in JavaScriptCore, not Node.js. Bundle npm packages into one file, and use web APIs
such as `fetch` rather than Node modules such as `fs`. There is no local database; reach one over HTTP.

[`examples/`](examples) has a static site, a Supabase function, Go and Rust WASM functions, and a proxy.

## Performance

Measured on an iPhone 15 Pro over Wi-Fi with k6, 28 keep-alive connections, 6 seconds per run:

| Endpoint | Requests/s | p95 latency | Failed |
|---|---:|---:|---:|
| JavaScript function, 27 B JSON | 3,481–3,672 | 10–11 ms | 0 |
| Static page, 1.2 KB HTML | 1,595–1,641 | 42 ms | 0 |

These are short hello-world runs. A function that calls a database or another API will be slower.
The iPhone X has not been measured yet. See the [full report](bench/results/2026-12-25-wifi-http.md) (in Indonesian).

## Limitations

- The server stops when the app leaves the foreground.
- WebSockets are not supported.
- A JavaScript function stuck in an endless loop times out, but its thread keeps running until the app restarts. WASM functions are stopped.
- There are no preview deployments per branch.

## Repository

| Path | Contents |
|---|---|
| `pocketlab/` | iOS app: server, runtimes, deploy store, UI |
| `pocketlabTests/` | Unit and end-to-end tests |
| `cli/` | `pocket` command-line tool (Swift) |
| `relay/` | Public tunnel relay (Node.js) |
| `templates/` | GitHub Actions workflow |
| `examples/`, `bench/`, `design/` | Sample projects, benchmarks, Pen designs |
| `PLAN.md` | Plan and status (in Indonesian) |

To run the tests, build the app first, then test:

```bash
DEST='platform=iOS Simulator,name=iPhone 17'
xcodebuild build -project pocketlab.xcodeproj -scheme pocketlab -destination "$DEST"
xcodebuild test  -project pocketlab.xcodeproj -scheme pocketlab -destination "$DEST"
```

## License

PocketLab is available under the [MIT License](LICENSE). It includes
[wasm3](https://github.com/wasm3/wasm3), also under the [MIT License](pocketlab/ThirdParty/wasm3/LICENSE-wasm3.txt).
