# How a memory book is laid out

The rules behind `macos/MomentsCore/Sources/MomentsCore/MemoryBook/AlbumComposer.swift` (what shares a page) and `macos/MomentsCore/Sources/MomentsCore/MemoryBook/AlbumPageLayout.swift` (where it goes on the page).
Status (2026-12-22): built from the recommended mock-up. The owner allowed merging it and looks at the result afterwards, so a rule may still change.
Distances are for A5 and grow with the paper; type sizes do not.

## Which photo matters

| Size | When |
|---|---|
| large | both people wrote about the photo (a memory or a reply), or both marked it a favourite |
| middle | one of them did |
| small | the rest |

Each section (a month or a collection; in a chapter's book, a day) has one main photo: the largest size first, then the most words, then the automatic selection's order, then time.
When the partner's words are left out of the book, they do not count here either.

## Which page

The cover is page 1, the footprints map page 2 and its summary page 3; without a map the summary takes both pages.
In a chapter's book the summary is what the people wrote about the chapter. Without a map, and when it takes at most a quarter of a page, it stands above the first day's heading instead.
A map without a summary faces the first section when that is a small one; otherwise it closes the book.
Every section then opens on a left page, and no page is blank.

| Section | Left page | Right page |
|---|---|---|
| one photo | heading and words | the photo |
| words of the main photo taller than 42% of the page | heading and words | the main photo; the other photos share the next spread (a single one goes under the words when it fits) |
| main photo large and upright, at most 2 others | heading, words, the others | the main photo over the whole page |
| main photo middle and sideways, at most 2 others, main photo on the left in the spread before | heading and the others | the main photo and its words |
| otherwise | heading, main photo, words | up to 4 others; more continue on further spreads |
| two months in a row with at most 2 photos each, none large | the first month | the second month |

Words about a day or a place, not about one photo, come first: under the heading when heading and words stay within 35% of the page.
Longer ones fill the left page and continue on the next left ones, the main photo and then the others facing them.
A day with words and no photo is printed too: a short one shares a spread with another small day, a longer one has its heading on the left and its words on the right.

Words longer than a page continue on the next left page, beside the other photos.
A photo that is not the main one, but whose words need a page, gets a spread of its own at the end of its section.
Nothing is left out to make a page fit.

## On the page

- Photos are printed whole. Only the cover and a photo that fills its page are cropped; a photo fills a page only when its shape is between 0.55 and 0.90 and no known face would be cut.
- A large sideways photo spans the paper's width; a middle one stays within the margins.
- Small photos stand in rows of one, words beside it and sides alternating, or of two at the same height, words under each.
  Every combination is tried, shrinking in steps of 4% down to 52%; the one with the largest photos, no tiny one and no cramped words wins.
- Beside a large main photo no other photo is larger.
- Two photos in a row from the same day and place without words share one line. A photo without words gets no empty line and no hint to write.

## Changing one page

- A page offers up to four layouts; the first is the automatic one. Choosing another leaves every other page as it is.
- A photo can be swapped for another of the same month or collection that is not in the book. The new photo takes the old one's place and size, with its own words; the other pages move only when its words need more or fewer pages. A new shape that does not fit is printed whole inside the old photo's frame.
- When the old photo's words are in the book, one quiet line above the candidates says that they leave the page and stay in Moments. A photo without words, or one whose words are left out already, gets no line.
- A page can go without words: day and place stay, and nothing is deleted in the app.
- The edits are kept with the hand-picked photos (`AnnualAlbumEdits`), on this device. When other photos come to a page, its layout is automatic again; swaps and hidden words stay with their photos.
