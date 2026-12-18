// Frozen samples of every sync format (see SyncFormatSampleTests.swift).
// Never edit a sample: it is what devices of that format put in a zone and
// what they read back. A new format adds a new constant, made with
// testWriteTheCurrentFormatSample, and lists it in `all`. All values are
// synthetic.

enum SyncFormatSamples {
    static let all: [String] = [format1]

    /// Format 1: every build before the sync format existed, and the first
    /// builds with it (frozen 2026-12-06 from app version 0.10).
    static let format1 = #"""
{
  "format": 1,
  "owner": "_owner0000000000000000000000000001",
  "partner": "_partner00000000000000000000000002",
  "fields": {
    "CollectionMemory": {"authorAccountID":"string","createdAt":"date","scopeKey":"string","scopeRaw":"string","sourceNoteID":"reference","text":"string","updatedAt":"date"},
    "Comment": {"authorAccountID":"string","createdAt":"date","memoryID":"reference","parentCommentID":"reference","text":"string","updatedAt":"date"},
    "Favorite": {"accountID":"string","changedAt":"date","isFavorite":"bool","mediaID":"reference"},
    "MediaItem": {"captureDate":"date","deletedAt":"date","deletedBy":"string","duration":"double","height":"int","isScreenshot":"bool","kindRaw":"string","latitude":"double","localDayKey":"string","localTimeZoneOffsetMinutes":"int","longitude":"double","originalContentHash":"string","ownerAccountID":"string","perceptualHash":"string","placeID":"reference","timeConfidenceRaw":"string","timeZoneIdentifier":"string","tripID":"reference","updatedAt":"date","updatedBy":"string","userCorrectedCaptureDateUTC":"date","width":"int"},
    "MediaTag": {"mediaID":"reference","tagID":"reference","updatedAt":"date","updatedBy":"string"},
    "Memory": {"authorAccountID":"string","createdAt":"date","mediaID":"reference","revision":"int","text":"string","updatedAt":"date","updatedBy":"string"},
    "MemoryRevision": {"baseRevision":"int","editedAt":"date","editedBy":"string","memoryID":"reference","reason":"string","text":"string"},
    "PhotoNote": {"authorAccountID":"string","createdAt":"date","mediaID":"reference","text":"string","updatedAt":"date"},
    "Place": {"kindRaw":"string","latitude":"double","longitude":"double","mapLink":"string","name":"string","parentID":"reference","updatedAt":"date","updatedBy":"string"},
    "PlaceNote": {"authorAccountID":"string","placeKey":"string","placeName":"string","sourceNoteID":"reference","text":"string","updatedAt":"date"},
    "PlaceOverride": {"accountID":"string","latitude":"double","longitude":"double","mapLinkOverride":"string","mediaID":"reference","nameOverride":"string","placeID":"reference","updatedAt":"date","updatedBy":"string"},
    "PreviewAsset": {"mediaID":"reference","preview":"asset","updatedAt":"date","updatedBy":"string"},
    "Tag": {"displayName":"string","normalizedName":"string","updatedAt":"date","updatedBy":"string"},
    "Trip": {"confirmedAt":"date","endDate":"date","mergeOverrideID":"string","name":"string","overrideName":"string","splitOverrideDayKeys":"string","startDate":"date","suggestionStatusRaw":"string","updatedAt":"date","updatedBy":"string"},
    "UserGroup": {"createdAt":"date","kindRaw":"string","name":"string","ownerAccountID":"string","rulesData":"data","updatedAt":"date"},
    "UserGroupItem": {"addedAt":"date","addedBy":"string","excluded":"bool","groupID":"reference","mediaID":"reference"}
  },
  "records": [
    {"type": "Place", "recordName": "Place-place-city",
     "wire": {"kindRaw":"string city","latitude":"double 0.015625","longitude":"double -0.03125","mapLink":"string maps://synthetic/city","mid":"string place-city","name":"string Synthetic City","updatedAt":"date 1700000010000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"kindRaw":"string city","latitude":"double 0.015625","longitude":"double -0.03125","mapLink":"string maps://synthetic/city","name":"string Synthetic City","updatedAt":"date 1700000010000","updatedBy":"string local-me"},"id":"place-city"},
     "partner": {"fields":{"kindRaw":"string city","latitude":"double 0.015625","longitude":"double -0.03125","mapLink":"string maps://synthetic/city","name":"string Synthetic City","updatedAt":"date 1700000010000","updatedBy":"string _owner0000000000000000000000000001"},"id":"place-city"}},
    {"type": "Place", "recordName": "Place-place-spot",
     "wire": {"kindRaw":"string spot","latitude":"double 0.0078125","longitude":"double -0.0234375","mid":"string place-spot","name":"string Synthetic Spot","parentID":"reference place-city","updatedAt":"date 1700000011000","updatedBy":"string _partner00000000000000000000000002"},
     "owner": {"fields":{"kindRaw":"string spot","latitude":"double 0.0078125","longitude":"double -0.0234375","name":"string Synthetic Spot","parentID":"reference place-city","updatedAt":"date 1700000011000","updatedBy":"string _partner00000000000000000000000002"},"id":"place-spot"},
     "partner": {"fields":{"kindRaw":"string spot","latitude":"double 0.0078125","longitude":"double -0.0234375","name":"string Synthetic Spot","parentID":"reference place-city","updatedAt":"date 1700000011000","updatedBy":"string local-me"},"id":"place-spot"}},
    {"type": "Tag", "recordName": "Tag-tag-sea",
     "wire": {"displayName":"string Sea","mid":"string tag-sea","normalizedName":"string sea","updatedAt":"date 1700000012000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"displayName":"string Sea","normalizedName":"string sea","updatedAt":"date 1700000012000","updatedBy":"string local-me"},"id":"tag-sea"},
     "partner": {"fields":{"displayName":"string Sea","normalizedName":"string sea","updatedAt":"date 1700000012000","updatedBy":"string _owner0000000000000000000000000001"},"id":"tag-sea"}},
    {"type": "Trip", "recordName": "Trip-trip-1",
     "wire": {"confirmedAt":"date 1700000020000","endDate":"date 1700086400000","mergeOverrideID":"string trip-0","mid":"string trip-1","name":"string Synthetic trip","overrideName":"string A synthetic name","splitOverrideDayKeys":"string 2023-11-14,2023-11-15","startDate":"date 1700000000000","suggestionStatusRaw":"string confirmed","updatedAt":"date 1700000021000","updatedBy":"string _partner00000000000000000000000002"},
     "owner": {"fields":{"confirmedAt":"date 1700000020000","endDate":"date 1700086400000","mergeOverrideID":"string trip-0","name":"string Synthetic trip","overrideName":"string A synthetic name","splitOverrideDayKeys":"string 2023-11-14,2023-11-15","startDate":"date 1700000000000","suggestionStatusRaw":"string confirmed","updatedAt":"date 1700000021000","updatedBy":"string _partner00000000000000000000000002"},"id":"trip-1"},
     "partner": {"fields":{"confirmedAt":"date 1700000020000","endDate":"date 1700086400000","mergeOverrideID":"string trip-0","name":"string Synthetic trip","overrideName":"string A synthetic name","splitOverrideDayKeys":"string 2023-11-14,2023-11-15","startDate":"date 1700000000000","suggestionStatusRaw":"string confirmed","updatedAt":"date 1700000021000","updatedBy":"string local-me"},"id":"trip-1"}},
    {"type": "Trip", "recordName": "h-Trip-04a8506f4f341c34-3df7fd0065cdfe2e",
     "wire": {"mid":"string Synthetic trip / two","name":"string Synthetic trip two","startDate":"date 1700200000000","updatedAt":"date 1700000022000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"name":"string Synthetic trip two","startDate":"date 1700200000000","updatedAt":"date 1700000022000","updatedBy":"string local-me"},"id":"Synthetic trip / two"},
     "partner": {"fields":{"name":"string Synthetic trip two","startDate":"date 1700200000000","updatedAt":"date 1700000022000","updatedBy":"string _owner0000000000000000000000000001"},"id":"Synthetic trip / two"}},
    {"type": "MediaItem", "recordName": "MediaItem-media-his",
     "wire": {"captureDate":"date 1700000100000","duration":"double 0.0","height":"int 3000","isScreenshot":"bool false","kindRaw":"string photo","latitude":"double 0.0078125","localDayKey":"string 2023-11-14","localTimeZoneOffsetMinutes":"int 60","longitude":"double -0.0234375","mid":"string media-his","originalContentHash":"string sha256-synthetic-his","ownerAccountID":"string _owner0000000000000000000000000001","perceptualHash":"string 00ff00ff00ff00ff","placeID":"reference place-spot","timeConfidenceRaw":"string exif","timeZoneIdentifier":"string Etc/GMT-1","tripID":"reference trip-1","updatedAt":"date 1700000030000","updatedBy":"string _owner0000000000000000000000000001","userCorrectedCaptureDateUTC":"date 1700000090000","width":"int 4000"},
     "owner": {"fields":{"captureDate":"date 1700000100000","duration":"double 0.0","height":"int 3000","isScreenshot":"bool false","kindRaw":"string photo","latitude":"double 0.0078125","localDayKey":"string 2023-11-14","localTimeZoneOffsetMinutes":"int 60","longitude":"double -0.0234375","originalContentHash":"string sha256-synthetic-his","ownerAccountID":"string local-me","perceptualHash":"string 00ff00ff00ff00ff","placeID":"reference place-spot","timeConfidenceRaw":"string exif","timeZoneIdentifier":"string Etc/GMT-1","tripID":"reference trip-1","updatedAt":"date 1700000030000","updatedBy":"string local-me","userCorrectedCaptureDateUTC":"date 1700000090000","width":"int 4000"},"id":"media-his"},
     "partner": {"fields":{"captureDate":"date 1700000100000","duration":"double 0.0","height":"int 3000","isScreenshot":"bool false","kindRaw":"string photo","latitude":"double 0.0078125","localDayKey":"string 2023-11-14","localTimeZoneOffsetMinutes":"int 60","longitude":"double -0.0234375","originalContentHash":"string sha256-synthetic-his","ownerAccountID":"string _owner0000000000000000000000000001","perceptualHash":"string 00ff00ff00ff00ff","placeID":"reference place-spot","timeConfidenceRaw":"string exif","timeZoneIdentifier":"string Etc/GMT-1","tripID":"reference trip-1","updatedAt":"date 1700000030000","updatedBy":"string _owner0000000000000000000000000001","userCorrectedCaptureDateUTC":"date 1700000090000","width":"int 4000"},"id":"media-his"}},
    {"type": "MediaItem", "recordName": "MediaItem-media-hers",
     "wire": {"captureDate":"date 1700000200000","deletedAt":"date 1700000300000","deletedBy":"string _partner00000000000000000000000002","duration":"double 12.5","height":"int 1080","isScreenshot":"bool false","kindRaw":"string video","localDayKey":"string 2023-11-14","mid":"string media-hers","originalContentHash":"string sha256-synthetic-hers","ownerAccountID":"string _partner00000000000000000000000002","tripID":"reference trip-1","updatedAt":"date 1700000031000","updatedBy":"string _partner00000000000000000000000002","width":"int 1920"},
     "owner": {"fields":{"captureDate":"date 1700000200000","deletedAt":"date 1700000300000","deletedBy":"string _partner00000000000000000000000002","duration":"double 12.5","height":"int 1080","isScreenshot":"bool false","kindRaw":"string video","localDayKey":"string 2023-11-14","originalContentHash":"string sha256-synthetic-hers","ownerAccountID":"string _partner00000000000000000000000002","tripID":"reference trip-1","updatedAt":"date 1700000031000","updatedBy":"string _partner00000000000000000000000002","width":"int 1920"},"id":"media-hers"},
     "partner": {"fields":{"captureDate":"date 1700000200000","deletedAt":"date 1700000300000","deletedBy":"string local-me","duration":"double 12.5","height":"int 1080","isScreenshot":"bool false","kindRaw":"string video","localDayKey":"string 2023-11-14","originalContentHash":"string sha256-synthetic-hers","ownerAccountID":"string local-me","tripID":"reference trip-1","updatedAt":"date 1700000031000","updatedBy":"string local-me","width":"int 1920"},"id":"media-hers"}},
    {"type": "MediaItem", "recordName": "MediaItem-media-before-sharing",
     "wire": {"captureDate":"date 1700000150000","height":"int 2000","isScreenshot":"bool false","kindRaw":"string photo","localDayKey":"string 2023-11-14","mid":"string media-before-sharing","originalContentHash":"string sha256-synthetic-early","ownerAccountID":"string _owner0000000000000000000000000001","tripID":"reference trip-1","updatedAt":"date 1700000033000","updatedBy":"string _owner0000000000000000000000000001","width":"int 3000"},
     "owner": {"fields":{"captureDate":"date 1700000150000","height":"int 2000","isScreenshot":"bool false","kindRaw":"string photo","localDayKey":"string 2023-11-14","originalContentHash":"string sha256-synthetic-early","ownerAccountID":"string local-me","tripID":"reference trip-1","updatedAt":"date 1700000033000","updatedBy":"string local-me","width":"int 3000"},"id":"media-before-sharing"},
     "partner": {"fields":{"captureDate":"date 1700000150000","height":"int 2000","isScreenshot":"bool false","kindRaw":"string photo","localDayKey":"string 2023-11-14","originalContentHash":"string sha256-synthetic-early","ownerAccountID":"string _owner0000000000000000000000000001","tripID":"reference trip-1","updatedAt":"date 1700000033000","updatedBy":"string _owner0000000000000000000000000001","width":"int 3000"},"id":"media-before-sharing"},
     "held": {"fields":{"captureDate":"date 1700000150000","height":"int 2000","isScreenshot":"bool false","kindRaw":"string photo","localDayKey":"string 2023-11-14","originalContentHash":"string sha256-synthetic-early","tripID":"reference trip-1","updatedAt":"date 1700000033000","updatedBy":"string local-me","width":"int 3000"},"id":"media-before-sharing"}},
    {"type": "PreviewAsset", "recordName": "PreviewAsset-preview:media-his",
     "wire": {"mediaID":"reference media-his","mid":"string preview:media-his","preview":"asset 5a5a5a5a 400000 2048 1536","updatedAt":"date 1700000032000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"mediaID":"reference media-his","preview":"asset 5a5a5a5a 400000 2048 1536","updatedAt":"date 1700000032000","updatedBy":"string local-me"},"id":"preview:media-his"},
     "partner": {"fields":{"mediaID":"reference media-his","preview":"asset 5a5a5a5a 400000 2048 1536","updatedAt":"date 1700000032000","updatedBy":"string _owner0000000000000000000000000001"},"id":"preview:media-his"}},
    {"type": "Memory", "recordName": "Memory-memory-his",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000040000","mediaID":"reference media-his","mid":"string memory-his","revision":"int 3","text":"string Synthetic words of his","updatedAt":"date 1700000041000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000040000","mediaID":"reference media-his","revision":"int 3","text":"string Synthetic words of his","updatedAt":"date 1700000041000","updatedBy":"string local-me"},"id":"memory-his"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000040000","mediaID":"reference media-his","revision":"int 3","text":"string Synthetic words of his","updatedAt":"date 1700000041000","updatedBy":"string _owner0000000000000000000000000001"},"id":"memory-his"}},
    {"type": "Memory", "recordName": "Memory-memory-hers",
     "wire": {"authorAccountID":"string _partner00000000000000000000000002","createdAt":"date 1700000042000","mediaID":"reference media-his","mid":"string memory-hers","revision":"int 1","text":"string Synthetic words of hers","updatedAt":"date 1700000043000","updatedBy":"string _partner00000000000000000000000002"},
     "owner": {"fields":{"authorAccountID":"string _partner00000000000000000000000002","createdAt":"date 1700000042000","mediaID":"reference media-his","revision":"int 1","text":"string Synthetic words of hers","updatedAt":"date 1700000043000","updatedBy":"string _partner00000000000000000000000002"},"id":"memory-hers"},
     "partner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000042000","mediaID":"reference media-his","revision":"int 1","text":"string Synthetic words of hers","updatedAt":"date 1700000043000","updatedBy":"string local-me"},"id":"memory-hers"}},
    {"type": "Memory", "recordName": "Memory-memory-before-sharing",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000034000","mediaID":"reference media-before-sharing","mid":"string memory-before-sharing","revision":"int 1","text":"string Synthetic words from before","updatedAt":"date 1700000035000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000034000","mediaID":"reference media-before-sharing","revision":"int 1","text":"string Synthetic words from before","updatedAt":"date 1700000035000","updatedBy":"string local-me"},"id":"memory-before-sharing"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000034000","mediaID":"reference media-before-sharing","revision":"int 1","text":"string Synthetic words from before","updatedAt":"date 1700000035000","updatedBy":"string _owner0000000000000000000000000001"},"id":"memory-before-sharing"},
     "held": {"fields":{"createdAt":"date 1700000034000","mediaID":"reference media-before-sharing","revision":"int 1","text":"string Synthetic words from before","updatedAt":"date 1700000035000","updatedBy":"string local-me"},"id":"memory-before-sharing"}},
    {"type": "MemoryRevision", "recordName": "MemoryRevision-revision-1",
     "wire": {"baseRevision":"int 2","editedAt":"date 1700000044000","editedBy":"string _partner00000000000000000000000002","memoryID":"reference memory-his","mid":"string revision-1","reason":"string conflict","text":"string Earlier synthetic words"},
     "owner": {"fields":{"baseRevision":"int 2","editedAt":"date 1700000044000","editedBy":"string _partner00000000000000000000000002","memoryID":"reference memory-his","reason":"string conflict","text":"string Earlier synthetic words"},"id":"revision-1"},
     "partner": {"fields":{"baseRevision":"int 2","editedAt":"date 1700000044000","editedBy":"string local-me","memoryID":"reference memory-his","reason":"string conflict","text":"string Earlier synthetic words"},"id":"revision-1"}},
    {"type": "MediaTag", "recordName": "MediaTag-media-his:tag-sea",
     "wire": {"mediaID":"reference media-his","mid":"string media-his:tag-sea","tagID":"reference tag-sea","updatedAt":"date 1700000045000","updatedBy":"string _partner00000000000000000000000002"},
     "owner": {"fields":{"mediaID":"reference media-his","tagID":"reference tag-sea","updatedAt":"date 1700000045000","updatedBy":"string _partner00000000000000000000000002"},"id":"media-his:tag-sea"},
     "partner": {"fields":{"mediaID":"reference media-his","tagID":"reference tag-sea","updatedAt":"date 1700000045000","updatedBy":"string local-me"},"id":"media-his:tag-sea"}},
    {"type": "Favorite", "recordName": "Favorite-media-his:_owner0000000000000000000000000001",
     "wire": {"accountID":"string _owner0000000000000000000000000001","changedAt":"date 1700000046000","isFavorite":"bool true","mediaID":"reference media-his","mid":"string media-his:_owner0000000000000000000000000001"},
     "owner": {"fields":{"accountID":"string local-me","changedAt":"date 1700000046000","isFavorite":"bool true","mediaID":"reference media-his"},"id":"media-his:local-me"},
     "partner": {"fields":{"accountID":"string _owner0000000000000000000000000001","changedAt":"date 1700000046000","isFavorite":"bool true","mediaID":"reference media-his"},"id":"media-his:_owner0000000000000000000000000001"}},
    {"type": "Favorite", "recordName": "Favorite-media-his:_partner00000000000000000000000002",
     "wire": {"accountID":"string _partner00000000000000000000000002","changedAt":"date 1700000047000","isFavorite":"bool false","mediaID":"reference media-his","mid":"string media-his:_partner00000000000000000000000002"},
     "owner": {"fields":{"accountID":"string _partner00000000000000000000000002","changedAt":"date 1700000047000","isFavorite":"bool false","mediaID":"reference media-his"},"id":"media-his:_partner00000000000000000000000002"},
     "partner": {"fields":{"accountID":"string local-me","changedAt":"date 1700000047000","isFavorite":"bool false","mediaID":"reference media-his"},"id":"media-his:local-me"}},
    {"type": "PlaceOverride", "recordName": "PlaceOverride-media-his:_owner0000000000000000000000000001",
     "wire": {"accountID":"string _owner0000000000000000000000000001","latitude":"double 0.00390625","longitude":"double -0.01171875","mapLinkOverride":"string maps://synthetic/corner","mediaID":"reference media-his","mid":"string media-his:_owner0000000000000000000000000001","nameOverride":"string A synthetic corner","placeID":"reference place-spot","updatedAt":"date 1700000048000","updatedBy":"string _owner0000000000000000000000000001"},
     "owner": {"fields":{"accountID":"string local-me","latitude":"double 0.00390625","longitude":"double -0.01171875","mapLinkOverride":"string maps://synthetic/corner","mediaID":"reference media-his","nameOverride":"string A synthetic corner","placeID":"reference place-spot","updatedAt":"date 1700000048000","updatedBy":"string local-me"},"id":"media-his:local-me"},
     "partner": {"fields":{"accountID":"string _owner0000000000000000000000000001","latitude":"double 0.00390625","longitude":"double -0.01171875","mapLinkOverride":"string maps://synthetic/corner","mediaID":"reference media-his","nameOverride":"string A synthetic corner","placeID":"reference place-spot","updatedAt":"date 1700000048000","updatedBy":"string _owner0000000000000000000000000001"},"id":"media-his:_owner0000000000000000000000000001"}},
    {"type": "UserGroup", "recordName": "UserGroup-group-1",
     "wire": {"createdAt":"date 1700000050000","kindRaw":"string smart","mid":"string group-1","name":"string Synthetic collection","ownerAccountID":"string _owner0000000000000000000000000001","rulesData":"data eyJydWxlcyI6W119","updatedAt":"date 1700000051000"},
     "owner": {"fields":{"createdAt":"date 1700000050000","kindRaw":"string smart","name":"string Synthetic collection","ownerAccountID":"string local-me","rulesData":"data eyJydWxlcyI6W119","updatedAt":"date 1700000051000"},"id":"group-1"},
     "partner": {"fields":{"createdAt":"date 1700000050000","kindRaw":"string smart","name":"string Synthetic collection","ownerAccountID":"string _owner0000000000000000000000000001","rulesData":"data eyJydWxlcyI6W119","updatedAt":"date 1700000051000"},"id":"group-1"}},
    {"type": "UserGroupItem", "recordName": "UserGroupItem-group-1:media-his",
     "wire": {"addedAt":"date 1700000052000","addedBy":"string _partner00000000000000000000000002","excluded":"bool false","groupID":"reference group-1","mediaID":"reference media-his","mid":"string group-1:media-his"},
     "owner": {"fields":{"addedAt":"date 1700000052000","addedBy":"string _partner00000000000000000000000002","excluded":"bool false","groupID":"reference group-1","mediaID":"reference media-his"},"id":"group-1:media-his"},
     "partner": {"fields":{"addedAt":"date 1700000052000","addedBy":"string local-me","excluded":"bool false","groupID":"reference group-1","mediaID":"reference media-his"},"id":"group-1:media-his"}},
    {"type": "PhotoNote", "recordName": "PhotoNote-note-his",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000053000","mediaID":"reference media-his","mid":"string note-his","text":"string A synthetic note","updatedAt":"date 1700000054000"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000053000","mediaID":"reference media-his","text":"string A synthetic note","updatedAt":"date 1700000054000"},"id":"note-his"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000053000","mediaID":"reference media-his","text":"string A synthetic note","updatedAt":"date 1700000054000"},"id":"note-his"}},
    {"type": "PlaceNote", "recordName": "PlaceNote-place-note-hers",
     "wire": {"authorAccountID":"string _partner00000000000000000000000002","mid":"string place-note-hers","placeKey":"string place-spot","placeName":"string Synthetic Spot","sourceNoteID":"reference note-his","text":"string Her synthetic words about the spot","updatedAt":"date 1700000055000"},
     "owner": {"fields":{"authorAccountID":"string _partner00000000000000000000000002","placeKey":"string place-spot","placeName":"string Synthetic Spot","sourceNoteID":"reference note-his","text":"string Her synthetic words about the spot","updatedAt":"date 1700000055000"},"id":"place-note-hers"},
     "partner": {"fields":{"authorAccountID":"string local-me","placeKey":"string place-spot","placeName":"string Synthetic Spot","sourceNoteID":"reference note-his","text":"string Her synthetic words about the spot","updatedAt":"date 1700000055000"},"id":"place-note-hers"}},
    {"type": "CollectionMemory", "recordName": "CollectionMemory-day-his",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000056000","mid":"string day-his","scopeKey":"string 2023-11-14","scopeRaw":"string day","sourceNoteID":"reference note-his","text":"string His synthetic words about the day","updatedAt":"date 1700000057000"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000056000","scopeKey":"string 2023-11-14","scopeRaw":"string day","sourceNoteID":"reference note-his","text":"string His synthetic words about the day","updatedAt":"date 1700000057000"},"id":"day-his"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000056000","scopeKey":"string 2023-11-14","scopeRaw":"string day","sourceNoteID":"reference note-his","text":"string His synthetic words about the day","updatedAt":"date 1700000057000"},"id":"day-his"}},
    {"type": "Comment", "recordName": "Comment-comment-hers",
     "wire": {"authorAccountID":"string _partner00000000000000000000000002","createdAt":"date 1700000058000","memoryID":"reference memory-his","mid":"string comment-hers","text":"string Her synthetic comment","updatedAt":"date 1700000058000"},
     "owner": {"fields":{"authorAccountID":"string _partner00000000000000000000000002","createdAt":"date 1700000058000","memoryID":"reference memory-his","text":"string Her synthetic comment","updatedAt":"date 1700000058000"},"id":"comment-hers"},
     "partner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000058000","memoryID":"reference memory-his","text":"string Her synthetic comment","updatedAt":"date 1700000058000"},"id":"comment-hers"}},
    {"type": "Comment", "recordName": "Comment-reply-his",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000059000","memoryID":"reference memory-his","mid":"string reply-his","parentCommentID":"reference comment-hers","text":"string His synthetic reply","updatedAt":"date 1700000059000"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000059000","memoryID":"reference memory-his","parentCommentID":"reference comment-hers","text":"string His synthetic reply","updatedAt":"date 1700000059000"},"id":"reply-his"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000059000","memoryID":"reference memory-his","parentCommentID":"reference comment-hers","text":"string His synthetic reply","updatedAt":"date 1700000059000"},"id":"reply-his"}},
    {"type": "Comment", "recordName": "Comment-comment-unsigned",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000060000","memoryID":"reference memory-before-sharing","mid":"string comment-unsigned","text":"string His unsigned synthetic comment","updatedAt":"date 1700000060000"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000060000","memoryID":"reference memory-before-sharing","text":"string His unsigned synthetic comment","updatedAt":"date 1700000060000"},"id":"comment-unsigned"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000060000","memoryID":"reference memory-before-sharing","text":"string His unsigned synthetic comment","updatedAt":"date 1700000060000"},"id":"comment-unsigned"},
     "held": {"fields":{"createdAt":"date 1700000060000","memoryID":"reference memory-before-sharing","text":"string His unsigned synthetic comment","updatedAt":"date 1700000060000"},"id":"comment-unsigned"}}
  ]
}
"""#

    /// Format 1 own-zone-only private types (added in Own-Zone 3C; never enter
    /// the shared zone, so kept separate from the frozen shared `format1` sample).
    static let ownPeopleFormat1 = #"""
{
  "format": 1,
  "owner": "_owner0000000000000000000000000001",
  "partner": "_partner00000000000000000000000002",
  "fields": {
    "FaceObservation": {"assignmentSource":"string","clusterID":"string","confirmed":"bool","createdAt":"date","mediaID":"reference","ownerAccountID":"string","personID":"reference","quality":"double","rectHeight":"double","rectWidth":"double","rectX":"double","rectY":"double","rejectedPersonIDs":"string","updatedAt":"date"},
    "KnownPlaceBook": {"ownerAccountID":"string","payloadData":"data","updatedAt":"date"},
    "PeopleGroup": {"memberPersonIDs":"string","name":"string","ownerAccountID":"string","sortOrder":"int","updatedAt":"date"},
    "Person": {"avatar":"asset","createdAt":"date","hidden":"bool","keyFaceID":"string","name":"string","ownerAccountID":"string","relation":"string","updatedAt":"date"}
  },
  "records": [
    {"type": "Person", "recordName": "Person-person-1",
     "wire": {"avatar":"asset 7b7b7b7b 12345 256 256","createdAt":"date 1700000070000","hidden":"bool false","keyFaceID":"string face-1","mid":"string person-1","name":"string Synthetic Person","ownerAccountID":"string _owner0000000000000000000000000001","relation":"string me","updatedAt":"date 1700000071000"},
     "owner": {"fields":{"avatar":"asset 7b7b7b7b 12345 256 256","createdAt":"date 1700000070000","hidden":"bool false","keyFaceID":"string face-1","name":"string Synthetic Person","ownerAccountID":"string local-me","relation":"string me","updatedAt":"date 1700000071000"},"id":"person-1"},
     "partner": {"fields":{"avatar":"asset 7b7b7b7b 12345 256 256","createdAt":"date 1700000070000","hidden":"bool false","keyFaceID":"string face-1","name":"string Synthetic Person","ownerAccountID":"string _owner0000000000000000000000000001","relation":"string me","updatedAt":"date 1700000071000"},"id":"person-1"}},
    {"type": "PeopleGroup", "recordName": "PeopleGroup-pg-family",
     "wire": {"memberPersonIDs":"string person-1,person-2","mid":"string pg-family","name":"string Family","ownerAccountID":"string _owner0000000000000000000000000001","sortOrder":"int 0","updatedAt":"date 1700000072000"},
     "owner": {"fields":{"memberPersonIDs":"string person-1,person-2","name":"string Family","ownerAccountID":"string local-me","sortOrder":"int 0","updatedAt":"date 1700000072000"},"id":"pg-family"},
     "partner": {"fields":{"memberPersonIDs":"string person-1,person-2","name":"string Family","ownerAccountID":"string _owner0000000000000000000000000001","sortOrder":"int 0","updatedAt":"date 1700000072000"},"id":"pg-family"}},
    {"type": "KnownPlaceBook", "recordName": "KnownPlaceBook-known-place-book",
     "wire": {"mid":"string known-place-book","ownerAccountID":"string _owner0000000000000000000000000001","payloadData":"data e30=","updatedAt":"date 1700000073000"},
     "owner": {"fields":{"ownerAccountID":"string local-me","payloadData":"data e30=","updatedAt":"date 1700000073000"},"id":"known-place-book"},
     "partner": {"fields":{"ownerAccountID":"string _owner0000000000000000000000000001","payloadData":"data e30=","updatedAt":"date 1700000073000"},"id":"known-place-book"}},
    {"type": "FaceObservation", "recordName": "FaceObservation-face-1",
     "wire": {"assignmentSource":"string user","clusterID":"string cluster-1","confirmed":"bool true","createdAt":"date 1700000074000","mediaID":"reference media-his","mid":"string face-1","ownerAccountID":"string _owner0000000000000000000000000001","personID":"reference person-1","quality":"double 0.875","rectHeight":"double 0.25","rectWidth":"double 0.25","rectX":"double 0.125","rectY":"double 0.125","rejectedPersonIDs":"string person-9","updatedAt":"date 1700000075000"},
     "owner": {"fields":{"assignmentSource":"string user","clusterID":"string cluster-1","confirmed":"bool true","createdAt":"date 1700000074000","mediaID":"reference media-his","ownerAccountID":"string local-me","personID":"reference person-1","quality":"double 0.875","rectHeight":"double 0.25","rectWidth":"double 0.25","rectX":"double 0.125","rectY":"double 0.125","rejectedPersonIDs":"string person-9","updatedAt":"date 1700000075000"},"id":"face-1"},
     "partner": {"fields":{"assignmentSource":"string user","clusterID":"string cluster-1","confirmed":"bool true","createdAt":"date 1700000074000","mediaID":"reference media-his","ownerAccountID":"string _owner0000000000000000000000000001","personID":"reference person-1","quality":"double 0.875","rectHeight":"double 0.25","rectWidth":"double 0.25","rectX":"double 0.125","rectY":"double 0.125","rejectedPersonIDs":"string person-9","updatedAt":"date 1700000075000"},"id":"face-1"}}
  ]
}
"""#

    /// Format 1 additive daily-sharing & circle types (added in S1 while
    /// keeping `SyncFormat.current == 1` and leaving frozen `format1` untouched).
    static let dailyCircleFormat1 = #"""
{
  "format": 1,
  "owner": "_owner0000000000000000000000000001",
  "partner": "_partner00000000000000000000000002",
  "fields": {
    "CircleMeta": {"createdAt":"date","iconGlyph":"string","kindRaw":"string","memberNamesJSON":"string","name":"string","ownerAccountID":"string","updatedAt":"date"},
    "DailyMoment": {"aiPlaceName":"string","aiPlaceNote":"string","authorAccountID":"string","authorDisplayName":"string","captureDate":"date","createdAt":"date","deletedAt":"date","mediaKindRaw":"string","motionClip":"asset","originalContentHash":"string","placeName":"string","preview":"asset","remarkText":"string","updatedAt":"date"},
    "DailyReaction": {"accountID":"string","changedAt":"date","dailyMomentID":"reference","isLiked":"bool"},
    "DailyReply": {"authorAccountID":"string","authorDisplayName":"string","createdAt":"date","dailyMomentID":"reference","parentReplyID":"reference","text":"string","updatedAt":"date"}
  },
  "records": [
    {"type": "CircleMeta", "recordName": "CircleMeta-circle-1",
     "wire": {"createdAt":"date 1700000080000","iconGlyph":"string cup.and.saucer","kindRaw":"string group","memberNamesJSON":"string {}","mid":"string circle-1","name":"string Synthetic Circle","ownerAccountID":"string _owner0000000000000000000000000001","updatedAt":"date 1700000081000"},
     "owner": {"fields":{"createdAt":"date 1700000080000","iconGlyph":"string cup.and.saucer","kindRaw":"string group","memberNamesJSON":"string {}","name":"string Synthetic Circle","ownerAccountID":"string local-me","updatedAt":"date 1700000081000"},"id":"circle-1"},
     "partner": {"fields":{"createdAt":"date 1700000080000","iconGlyph":"string cup.and.saucer","kindRaw":"string group","memberNamesJSON":"string {}","name":"string Synthetic Circle","ownerAccountID":"string _owner0000000000000000000000000001","updatedAt":"date 1700000081000"},"id":"circle-1"}},
    {"type": "DailyMoment", "recordName": "DailyMoment-dm-1",
     "wire": {"aiPlaceName":"string Synthetic Cafe","aiPlaceNote":"string Quiet corner","authorAccountID":"string _owner0000000000000000000000000001","authorDisplayName":"string Synthetic Owner","captureDate":"date 1700000082000","createdAt":"date 1700000082000","deletedAt":"date 1700000090000","mediaKindRaw":"string photo","mid":"string dm-1","motionClip":"asset 8c8c8c8c 250000 1280 720","originalContentHash":"string sha256-synthetic-daily","placeName":"string Synthetic Cafe","preview":"asset 6a6a6a6a 320000 2048 1536","remarkText":"string Morning pour-over","updatedAt":"date 1700000083000"},
     "owner": {"fields":{"aiPlaceName":"string Synthetic Cafe","aiPlaceNote":"string Quiet corner","authorAccountID":"string local-me","authorDisplayName":"string Synthetic Owner","captureDate":"date 1700000082000","createdAt":"date 1700000082000","deletedAt":"date 1700000090000","mediaKindRaw":"string photo","motionClip":"asset 8c8c8c8c 250000 1280 720","originalContentHash":"string sha256-synthetic-daily","placeName":"string Synthetic Cafe","preview":"asset 6a6a6a6a 320000 2048 1536","remarkText":"string Morning pour-over","updatedAt":"date 1700000083000"},"id":"dm-1"},
     "partner": {"fields":{"aiPlaceName":"string Synthetic Cafe","aiPlaceNote":"string Quiet corner","authorAccountID":"string _owner0000000000000000000000000001","authorDisplayName":"string Synthetic Owner","captureDate":"date 1700000082000","createdAt":"date 1700000082000","deletedAt":"date 1700000090000","mediaKindRaw":"string photo","motionClip":"asset 8c8c8c8c 250000 1280 720","originalContentHash":"string sha256-synthetic-daily","placeName":"string Synthetic Cafe","preview":"asset 6a6a6a6a 320000 2048 1536","remarkText":"string Morning pour-over","updatedAt":"date 1700000083000"},"id":"dm-1"}},
    {"type": "DailyReply", "recordName": "DailyReply-dr-1",
     "wire": {"authorAccountID":"string _partner00000000000000000000000002","authorDisplayName":"string Synthetic Partner","createdAt":"date 1700000084000","dailyMomentID":"reference dm-1","mid":"string dr-1","parentReplyID":"reference dr-0","text":"string Save me a cup","updatedAt":"date 1700000085000"},
     "owner": {"fields":{"authorAccountID":"string _partner00000000000000000000000002","authorDisplayName":"string Synthetic Partner","createdAt":"date 1700000084000","dailyMomentID":"reference dm-1","parentReplyID":"reference dr-0","text":"string Save me a cup","updatedAt":"date 1700000085000"},"id":"dr-1"},
     "partner": {"fields":{"authorAccountID":"string local-me","authorDisplayName":"string Synthetic Partner","createdAt":"date 1700000084000","dailyMomentID":"reference dm-1","parentReplyID":"reference dr-0","text":"string Save me a cup","updatedAt":"date 1700000085000"},"id":"dr-1"}},
    {"type": "DailyReaction", "recordName": "DailyReaction-dm-1:_partner00000000000000000000000002",
     "wire": {"accountID":"string _partner00000000000000000000000002","changedAt":"date 1700000086000","dailyMomentID":"reference dm-1","isLiked":"bool true","mid":"string dm-1:_partner00000000000000000000000002"},
     "owner": {"fields":{"accountID":"string _partner00000000000000000000000002","changedAt":"date 1700000086000","dailyMomentID":"reference dm-1","isLiked":"bool true"},"id":"dm-1:_partner00000000000000000000000002"},
     "partner": {"fields":{"accountID":"string local-me","changedAt":"date 1700000086000","dailyMomentID":"reference dm-1","isLiked":"bool true"},"id":"dm-1:local-me"}}
  ]
}
"""#

    /// Format 1 additive V13 couple-ritual types (added in V13-3/V13-4 while keeping
    /// `SyncFormat.current == 1` and leaving frozen `format1` untouched).
    /// Synced only in `[.shared, .own]`; never enters `.circle`.
    static let coupleRitualsFormat1 = #"""
{
  "format": 1,
  "owner": "_owner0000000000000000000000000001",
  "partner": "_partner00000000000000000000000002",
  "fields": {
    "MemoryStamp": {"accountID":"string","changedAt":"date","memoryID":"reference","stampKindRaw":"string"},
    "MilestoneDate": {"createdAt":"date","createdByAccountID":"string","dayKey":"string","kindRaw":"string","linkedTripID":"reference","note":"string","repeatsYearly":"bool","title":"string","updatedAt":"date","updatedBy":"string"},
    "TimeCapsule": {"authorAccountID":"string","createdAt":"date","groupID":"string","mediaID":"reference","sealedAt":"date","text":"string","title":"string","tripID":"reference","unlockDayKey":"string","updatedAt":"date"},
    "WishlistPlace": {"cityName":"string","countryCode":"string","createdAt":"date","displayName":"string","latitude":"double","longitude":"double","proposedByAccountID":"string","reason":"string","updatedAt":"date","updatedBy":"string","visitedAt":"date","visitedTripID":"reference"}
  },
  "records": [
    {"type": "MemoryStamp", "recordName": "MemoryStamp-memory-his:_partner00000000000000000000000002",
     "wire": {"accountID":"string _partner00000000000000000000000002","changedAt":"date 1700000091000","memoryID":"reference memory-his","mid":"string memory-his:_partner00000000000000000000000002","stampKindRaw":"string love"},
     "owner": {"fields":{"accountID":"string _partner00000000000000000000000002","changedAt":"date 1700000091000","memoryID":"reference memory-his","stampKindRaw":"string love"},"id":"memory-his:_partner00000000000000000000000002"},
     "partner": {"fields":{"accountID":"string local-me","changedAt":"date 1700000091000","memoryID":"reference memory-his","stampKindRaw":"string love"},"id":"memory-his:local-me"}},
    {"type": "TimeCapsule", "recordName": "TimeCapsule-capsule-1",
     "wire": {"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000092000","groupID":"string capsule-group-1","mediaID":"reference media-his","mid":"string capsule-1","sealedAt":"date 1700000092000","text":"string Synthetic sealed letter","title":"string For next autumn","tripID":"reference trip-1","unlockDayKey":"string 2027-11-14","updatedAt":"date 1700000093000"},
     "owner": {"fields":{"authorAccountID":"string local-me","createdAt":"date 1700000092000","groupID":"string capsule-group-1","mediaID":"reference media-his","sealedAt":"date 1700000092000","text":"string Synthetic sealed letter","title":"string For next autumn","tripID":"reference trip-1","unlockDayKey":"string 2027-11-14","updatedAt":"date 1700000093000"},"id":"capsule-1"},
     "partner": {"fields":{"authorAccountID":"string _owner0000000000000000000000000001","createdAt":"date 1700000092000","groupID":"string capsule-group-1","mediaID":"reference media-his","sealedAt":"date 1700000092000","text":"string Synthetic sealed letter","title":"string For next autumn","tripID":"reference trip-1","unlockDayKey":"string 2027-11-14","updatedAt":"date 1700000093000"},"id":"capsule-1"}},
    {"type": "MilestoneDate", "recordName": "MilestoneDate-couple:together-start",
     "wire": {"createdAt":"date 1700000094000","createdByAccountID":"string _owner0000000000000000000000000001","dayKey":"string 2022-06-15","kindRaw":"string togetherStart","linkedTripID":"reference trip-1","mid":"string couple:together-start","note":"string First evening walk","repeatsYearly":"bool true","title":"string Together","updatedAt":"date 1700000095000","updatedBy":"string _partner00000000000000000000000002"},
     "owner": {"fields":{"createdAt":"date 1700000094000","createdByAccountID":"string local-me","dayKey":"string 2022-06-15","kindRaw":"string togetherStart","linkedTripID":"reference trip-1","note":"string First evening walk","repeatsYearly":"bool true","title":"string Together","updatedAt":"date 1700000095000","updatedBy":"string _partner00000000000000000000000002"},"id":"couple:together-start"},
     "partner": {"fields":{"createdAt":"date 1700000094000","createdByAccountID":"string _owner0000000000000000000000000001","dayKey":"string 2022-06-15","kindRaw":"string togetherStart","linkedTripID":"reference trip-1","note":"string First evening walk","repeatsYearly":"bool true","title":"string Together","updatedAt":"date 1700000095000","updatedBy":"string local-me"},"id":"couple:together-start"}},
    {"type": "WishlistPlace", "recordName": "WishlistPlace-wish-1",
     "wire": {"cityName":"string Synthetic Harbor","countryCode":"string JP","createdAt":"date 1700000096000","displayName":"string Synthetic Harbor","latitude":"double 0.015","longitude":"double 0.025","mid":"string wish-1","proposedByAccountID":"string _partner00000000000000000000000002","reason":"string Autumn light","updatedAt":"date 1700000097000","updatedBy":"string _owner0000000000000000000000000001","visitedAt":"date 1700000098000","visitedTripID":"reference trip-1"},
     "owner": {"fields":{"cityName":"string Synthetic Harbor","countryCode":"string JP","createdAt":"date 1700000096000","displayName":"string Synthetic Harbor","latitude":"double 0.015","longitude":"double 0.025","proposedByAccountID":"string _partner00000000000000000000000002","reason":"string Autumn light","updatedAt":"date 1700000097000","updatedBy":"string local-me","visitedAt":"date 1700000098000","visitedTripID":"reference trip-1"},"id":"wish-1"},
     "partner": {"fields":{"cityName":"string Synthetic Harbor","countryCode":"string JP","createdAt":"date 1700000096000","displayName":"string Synthetic Harbor","latitude":"double 0.015","longitude":"double 0.025","proposedByAccountID":"string local-me","reason":"string Autumn light","updatedAt":"date 1700000097000","updatedBy":"string _owner0000000000000000000000000001","visitedAt":"date 1700000098000","visitedTripID":"reference trip-1"},"id":"wish-1"}}
  ]
}
"""#

    /// Format 1 additive V14 voice-memory type (added in V14-4 while keeping
    /// `SyncFormat.current == 1` and leaving frozen `format1` untouched).
    /// Synced only in `[.shared, .own]`; never enters `.circle`.
    static let voiceMemoryFormat1 = #"""
{
  "format": 1,
  "owner": "_owner0000000000000000000000000001",
  "partner": "_partner00000000000000000000000002",
  "fields": {
    "VoiceMemory": {"audio":"asset","audioSHA256":"string","authorAccountID":"string","byteCount":"int","codecRaw":"string","createdAt":"date","durationSeconds":"double","mediaID":"reference","transcript":"string","transcriptLocale":"string","updatedAt":"date","waveformBins":"data"}
  },
  "records": [
    {"type": "VoiceMemory", "recordName": "VoiceMemory-voice-1",
     "wire": {"audio":"asset aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 48000 0 0","audioSHA256":"string aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","authorAccountID":"string _owner0000000000000000000000000001","byteCount":"int 48000","codecRaw":"string aac_m4a","createdAt":"date 1700000099000","durationSeconds":"double 12.5","mediaID":"reference media-his","mid":"string voice-1","transcript":"string Waves against the stone pier","transcriptLocale":"string en-US","updatedAt":"date 1700000100000","waveformBins":"data QEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA"},
     "owner": {"fields":{"audio":"asset aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 48000 0 0","audioSHA256":"string aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","authorAccountID":"string local-me","byteCount":"int 48000","codecRaw":"string aac_m4a","createdAt":"date 1700000099000","durationSeconds":"double 12.5","mediaID":"reference media-his","transcript":"string Waves against the stone pier","transcriptLocale":"string en-US","updatedAt":"date 1700000100000","waveformBins":"data QEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA"},"id":"voice-1"},
     "partner": {"fields":{"audio":"asset aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 48000 0 0","audioSHA256":"string aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","authorAccountID":"string _owner0000000000000000000000000001","byteCount":"int 48000","codecRaw":"string aac_m4a","createdAt":"date 1700000099000","durationSeconds":"double 12.5","mediaID":"reference media-his","transcript":"string Waves against the stone pier","transcriptLocale":"string en-US","updatedAt":"date 1700000100000","waveformBins":"data QEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA"},"id":"voice-1"}}
  ]
}
"""#
}
