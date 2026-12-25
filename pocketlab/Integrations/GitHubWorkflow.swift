/// The GitHub Actions workflow users add to their repository, copied from the app.
/// Same text as `templates/github/pocket-release.yml`; a test keeps them identical.
nonisolated enum GitHubWorkflow {
    static let path = ".github/workflows/pocket-release.yml"

    static let yaml = #"""
    # Copy to .github/workflows/pocket-release.yml in the repository you want to deploy.
    # Every push to main builds the site and publishes a release with `pocket.zip`.
    # Then connect the repository once: Projects > Deploy from GitHub in the app,
    # or   pocket github <project> <owner>/<repo> --every 5
    # The iPhone polls the latest release and deploys new assets automatically.
    name: Pocket release

    on:
      push:
        branches: [main, master]
      workflow_dispatch:

    permissions:
      contents: write

    jobs:
      release:
        runs-on: ubuntu-latest
        steps:
          - uses: actions/checkout@v4

          # Replace with your build (npm, cargo --target wasm32-wasip1, GOOS=wasip1 go build, …).
          - name: Build
            run: |
              if [ -f package.json ]; then
                npm ci && npm run build
              elif [ -f index.html ]; then
                # Plain static site: publish the repository as is.
                mkdir -p dist
                rsync -a --exclude .git --exclude .github --exclude dist ./ dist/
              fi

          # The zip must contain the site at its root (plus manifest.json when needed).
          - name: Package
            run: |
              OUT=${POCKET_OUTPUT:-dist}
              [ -f manifest.json ] && cp manifest.json "$OUT/" || true
              (cd "$OUT" && zip -qr "$GITHUB_WORKSPACE/pocket.zip" .)

          - name: Publish release
            env:
              GH_TOKEN: ${{ github.token }}
            run: |
              TAG="pocket-$(date -u +%Y%m%d-%H%M%S)-${GITHUB_SHA::7}"
              gh release create "$TAG" pocket.zip --title "$TAG" --notes "Commit $GITHUB_SHA" --latest

    """#
}
