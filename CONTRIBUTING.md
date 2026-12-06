# Contributing to Project Echo

Thanks for your interest in contributing to Project Echo.

## Ways to Contribute

- **Report a Bug:** Open an issue using the [Bug Report](https://github.com/iamahungrymoose/echo/issues/new?template=bug_report.yml) template.
- **Suggest an Improvement:** Open an issue using the [Feature Request](https://github.com/iamahungrymoose/echo/issues/new?template=feature_request.yml) template.
- **Submit a Pull Request:** Fork the repo, create a topic branch, and open a PR against `main`.

## Local Development Setup

### Prerequisites
- macOS 15.0 (Sequoia) or later on Apple Silicon (M1-M5)
- Xcode 16+ or Swift 6.0+ Command Line Tools

### Build and Test
```bash
cd Echo
swift build
swift test
```

## Pull Request Guidelines

- **Privacy First:** Echo is 100% on-device. Do not introduce network telemetry, analytics, or unrequested outbound connections.
- **Keep Changes Focused:** Match the existing SwiftUI / AppKit style and avoid unrelated edits in the same PR.
- **Test Your Changes:** Run `swift test` in `Echo/` and verify any UI or audio-pipeline changes manually on macOS before opening a PR.
- **Third-Party Code:** Do not modify vendored upstream code in `Echo/Sources/CWhisper/` unless strictly necessary and clearly documented.

## License

By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
