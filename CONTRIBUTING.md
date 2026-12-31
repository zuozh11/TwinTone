# Contributing

Build from the repository root on macOS with Xcode Command Line Tools and uv.

```sh
./twintone build
./twintone test
```

Tests generate local ICC fixtures and synthetic charts. They require macOS frameworks, but they never start the camera or apply a display profile. For an optical change, describe how you controlled display brightness, camera position and ambient light. Include relative measurements on held-out patches when possible.

- The Cocoa host in `native/TwinTone.m` owns the windows, camera and optional video writers.
- `src/worker.py` coordinates brightness, paper white, fitting and review.
- `src/displays.py` and `native/Colors.m` manage display identity and recovery.
- `src/engine.py` and `src/icc.py` model the relative response and build the candidate profile.

Keep camera frames, real ICC files, device identifiers, personal file paths and recordings out of issues and commits. Use synthetic examples. The launcher keeps runtime outputs under ignored directories. Please check staged files explicitly before sending a pull request.
