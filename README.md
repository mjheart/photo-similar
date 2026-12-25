# Photo Similar

A small macOS app that finds look-alike photos in your System Photo Library and deletes the ones you choose. It runs in the background and is used through a web page at `http://127.0.0.1:8765`.

Similarity is computed on your Mac with Apple's Vision framework (image feature prints), using the Neural Engine when available.

## Requirements

- macOS 14 or later
- Xcode or the Command Line Tools (`xcode-select --install`)

## Run

```sh
./run.sh
```

The script builds `build/PhotoSimilar.app` if the sources changed, launches it and opens the page. Allow full access when macOS asks for Photos permission.

To stop the app:

```sh
pkill -x PhotoSimilar
```

## Use

- **Library**: browse photos, newest first. Click one to find photos similar to it.
- **Duplicates**: groups of similar photos taken on the same day.
- **Match threshold**: how far apart two photos may be and still count as alike. Lower is stricter.
- **Keep only this**: deletes the rest of the group. The kept photo is added to the deleted photos' albums, and becomes a favorite if any of them was one. Shared albums are left alone.
- **Rescan library**: picks up photos added, changed or removed since launch.

The first launch indexes the whole library, which takes a while for large ones. Results can be incomplete until it finishes.

## Deleting

Every deletion asks for confirmation in a macOS dialog. Deleted photos go to **Recently Deleted** in Photos and can be restored for 30 days.

## Privacy

- The server listens on `127.0.0.1` only and no photo data is sent to any service. macOS may download originals from iCloud Photos to analyze or display them.
- There is no login: while the app is running, other software on your Mac can reach it.

## Files it writes

| Path | Contents |
| --- | --- |
| `~/Library/Application Support/PhotoSimilar/features-r2.bin` | Cached feature prints |
| `~/Library/Logs/PhotoSimilar.log` | App log |

## Layout

| Path | Contents |
| --- | --- |
| `Sources/main.swift` | App startup and Photos library access |
| `Sources/Index.swift` | Feature prints, cache, grouping and indexing |
| `Sources/Web.swift` | Local HTTP server and API |
| `web/index.html` | Web interface |
| `Info.plist` | App bundle metadata |
| `run.sh` | Build and launch |

## License

Copyright (C) 2026 MJ Heart

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for details.
