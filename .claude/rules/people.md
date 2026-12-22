---
paths:
  - "macos/Sources/Moments/{People,Corrections,Stacks,Import,Film,Library}/**"
  - "macos/Sources/MomentsPhone/**"
  - "macos/MomentsCore/**/{People,Media,MemoryBook,Film,Import}/**"
---

# People and iCloud photos

- People prominence follows Apple Photos' actual behavior as far as it can be observed or is publicly documented; do not invent a ranking rule from a phrase like "main people".
  Observation notes and screenshots of the owner's library stay outside the repository.
- Original photos are downloaded from iCloud only when the owner opens a large view or plays a video, with two exceptions the owner made: packing a chapter film, and saving a memory book PDF ("What each flow sends off the device" in `docs/architecture.md`).
  Face scanning, burst detection and every other background job use only images already on the device; missing a very small face is an accepted cost.
- Face-scanning changes live in one task at a time; two implementers never edit them concurrently.
