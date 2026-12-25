# Photo Similar

A small macOS app that finds look-alike photos in your System Photo Library and deletes the ones you choose.

Similarity is computed on your Mac with Apple's Vision framework (image feature prints), using the Neural Engine when available.

## Requirements

- A Mac with Apple silicon, running macOS 14 or later
- Xcode or the Command Line Tools (`xcode-select --install`)

## Run

```sh
./run.sh
```

The script builds `build/PhotoSimilar.app` if the sources changed and launches it. Allow full access when macOS asks for Photos permission.

Closing the window quits the app.

## Use

- **Library**: browse photos, newest first. Click one to find photos similar to it.
- **Duplicates**: groups of similar photos taken on the same day.
- **Match threshold**: how far apart two photos may be and still count as alike. Lower is stricter.
- **File format and size**: shown under each photo. Hover over it, or open the side-by-side view, for the pixel dimensions. A larger file is not always the better one: a PNG screenshot can outweigh the HEIC original.
- **Side-by-side view**: the reference is on the left. The strip below shows the other photos, faded if not in the group; click one or use the arrow keys to show it on the right.
- **Keep only this**: deletes the rest of the group. The kept photo is added to the deleted photos' albums, and becomes a favorite if any of them was one. Shared albums are left alone.
- **Bursts**: deleting only some frames of a burst is refused, because it can remove the others too. Delete the whole burst here, or choose frames in Photos.
- **Rescan library**: picks up photos added, changed or removed since launch.

The first launch indexes the whole library, which takes a while for large ones. Results can be incomplete until it finishes.

## Deleting

Every deletion asks for confirmation in a macOS dialog. Deleted photos go to **Recently Deleted** in Photos and can be restored for 30 days.

## Privacy

No photo data is sent to any service. macOS may download originals from iCloud Photos to analyze or display them.

## Files it writes

| Path | Contents |
| --- | --- |
| `~/Library/Application Support/PhotoSimilar/features-r2.bin` | Cached feature prints |
| `~/Library/Logs/PhotoSimilar.log` | App log, including each deletion and its outcome |

## Layout

| Path | Contents |
| --- | --- |
| `Sources/App.swift` | App entry point and log |
| `Sources/Views.swift` | SwiftUI interface |
| `Sources/Model.swift` | App state: searching, deleting and rescanning |
| `Sources/Library.swift` | Photos library access |
| `Sources/Images.swift` | Image loading and caching |
| `Sources/Index.swift` | Feature prints, cache, grouping and indexing |
| `Info.plist` | App bundle metadata |
| `run.sh` | Build and launch |

## License

Copyright (C) 2026 MJ Heart

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for details.
