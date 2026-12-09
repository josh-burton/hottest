# Changelog

## Unreleased

- A test file that replaces `goldenFileComparator` in its own `setUp` gets that comparator in its tests, as with `flutter test`.
  hottest restored the file's comparator after the file's `setUp`, so the file's one was never used ([#10](https://github.com/passsy/hottest/issues/10)).
- Says what it does until the first test runs: building, compiling, bundling assets, starting workers, analyzing the test files.
  A terminal shows it on one line that updates in place. A log gets a line for each step that takes longer than 2 seconds.

## 0.1.0

- First release.
  Runs the tests of a Flutter or Dart project in warm workers, with the same outcome as `flutter test` and `dart test`.
- Compiles one entrypoint for all test files, incrementally, and caches the kernel and one kernel per package in `~/.cache/hottest`.
  On APFS the cached kernel and the one in `build/hottest` share their blocks instead of taking the disk space twice.
- Runs the tests that failed last time first, and the longest files first.
- `--watch` hot reloads saved files into the warm workers and reruns the selected tests.
- Replays a failed test in a fresh worker and reports tests that depend on state other tests left behind.
- Supports sharding, randomized order, JSON and JUnit reports, and coverage.
- Released as a native executable for macOS, Linux and Windows, installed by `install.sh` and `install.ps1`. `--version` prints the version.
- `hottest upgrade [version]` installs the latest release, or an earlier one.
  Once a day, hottest mentions a new release after a run, not on CI.
- `hottest cache` shows the kernel cache, `hottest cache clean` deletes it, `hottest cache max-size` limits it, 5 GB by default.
- Reads the test files with the analyzer the project has, in a process of its own, so hottest itself depends on no analyzer.
