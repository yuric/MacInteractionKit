# Contributing

Open a pull request with a focused change, a regression test and a note on
any change to the wire format. Keep the library dependency-free and keep
the sample, documentation and tests in sync. Run `swift test`,
`python3 verify.py` and a release build of `Examples/OtherApp` on macOS.
Use synthetic data only. Do not add capture of key input, free-form labels
or data from other applications. Screenshots stay opt-in and render only the
host app's own recorded view in-process. Never capture other windows, the
desktop or video. See [SECURITY.md](SECURITY.md)
for private reports. Contributions are under the [MIT license](LICENSE).

For connected capture run `python3 verify_service.py`. For dashboard or ingestion
changes run the [service checks](Service/README.md#development-checks) and test
one local registration through first replay. Use only synthetic events.
