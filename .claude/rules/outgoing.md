---
paths:
  - "macos/Sources/Moments/{DrawnFilm,Film,Notes,Translation,Voice,Weather,Diagnostics}/**"
  - "macos/Sources/Moments/Timeline/{ChapterCoverPicking,ChapterJudging,ChapterJudgeWords,SlideshowAudioPlayer}.swift"
  - "macos/Sources/Moments/Settings/{AppUpdates,SendDiagnosticsSheet,WeatherSettingsSection}.swift"
  - "macos/Sources/MomentsPhone/{Settings,Writing,Recent,Moments,ChapterRead,Chapters}/**"
  - "macos/MomentsCore/**/{AI,Chapters,DrawnFilm,Film,Translation,Voice,Weather,Diagnostics}/**"
---

# What the app sends out

The hard rules are in `AGENTS.md` (Privacy).
This table is a summary: the exact limits, exceptions and tests of each flow are in "What each flow sends off the device" in `docs/architecture.md`, and that text is the rule.
Nothing it does not list may be sent, and a new flow is the owner's decision.

| Flow | What may go, and where |
|---|---|
| memory organizing | the user's own words, the photo's date and place name, to the AI the user set up |
| judging a chapter's kind | a text description of the chapter with its name, whoever typed it, and the memories and replies on it (the partner's only from a shared chapter; nothing sealed or deleted), to that AI |
| chapter covers | once, thumbnails (≤512 px) of at most 12 photos and the words both people wrote on the chapter, shared or not, to that AI |
| chapter films | the chapter's package (words, days, rough places, who is in each photo, thumbnails, some copies ≤2048 px), through the owner's relay |
| drawn chapter films | at most 12 photos (≤512 px), the words, dates, towns, a typed chapter name and who is in each photo; once, stills of the drawn film with empty prints for the photos; the sentence the person submits to change a film; to that AI; nothing sealed, deleted, or the partner's photos and words from a chapter not shared |
| translation | on the device; with My AI, single texts (memories, replies, chapter names) with the terms to keep (a refinement the person asks for adds a little context), to that AI |
| historical weather | a coordinate rounded to 0.1° and the day, to WeatherKit |
| slideshow music, update checks | plain downloads from this repository's Releases, no user data |
| journaling suggestions | nothing |
| voice memories | audio stays on the person's devices and in iCloud; a partner's transcript only as text, when the person asks to refine its translation |
