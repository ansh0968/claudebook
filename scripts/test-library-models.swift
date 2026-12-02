// Combined folder/rendering model compatibility, appended to Models.swift on the smoke runner.
let libraryJSON = #"{"id":"combined","title":"Kept notes","pages":[],"createdAt":"2026-10-24T00:00:00Z","updatedAt":"2026-10-24T00:00:00Z","folderId":"chemistry","scratch":true,"expiresAt":"2026-10-31T00:00:00Z","deleteRequestedAt":"2026-10-24T01:00:00Z"}"#
let libraryNotebook = try JSONDecoder().decode(Notebook.self, from: Data(libraryJSON.utf8))
assert(libraryNotebook.folderId == "chemistry" && libraryNotebook.isScratch && libraryNotebook.expiryDate != nil)
assert(libraryNotebook.deleteRequestedAt == "2026-10-24T01:00:00Z")
let libraryRoundTrip = try JSONDecoder().decode(Notebook.self, from: JSONEncoder().encode(libraryNotebook))
assert(libraryRoundTrip == libraryNotebook)
print("Combined folders, scratch expiry and pending deletion notebook model passed")

// Older snapshots have neither field; synthesized Codable must keep accepting them.
let oldTextBoxJSON = #"{"text":"21rh+ 4T42","x":100,"y":200,"w":300,"h":50}"#
let oldTextBox = try JSONDecoder().decode(TextBox.self, from: Data(oldTextBoxJSON.utf8))
assert(oldTextBox.alts == nil && oldTextBox.confidence == nil)
let newTextBoxJSON = #"{"text":"21rh+ 4T42","x":100,"y":200,"w":300,"h":50,"alts":["21rh+ 4T42","2πrh + 4πr²","2πrh"],"confidence":0.42}"#
let newTextBox = try JSONDecoder().decode(TextBox.self, from: Data(newTextBoxJSON.utf8))
assert(newTextBox.alts?.count == 3 && newTextBox.confidence == 0.42)
let textBoxRoundTrip = try JSONDecoder().decode(TextBox.self, from: JSONEncoder().encode(newTextBox))
assert(textBoxRoundTrip == newTextBox)
let constructedTextBox = TextBox(text: "x", x: 0, y: 0, w: 10, h: 10)
assert(constructedTextBox.alts == nil && constructedTextBox.confidence == nil)
print("Vision TextBox old/new snapshot decoding and round trip passed")

// Main-page doubts omit `rough`; rough-sheet doubts carry 500x1600 sheetNumber, crop region and textBoxes.
assert(RoughGeometry.width == 500 && RoughGeometry.height == 1600)
let legacyDoubtJSON = #"{"id":"d1","pageId":"p1","region":{"x":100,"y":200,"w":300,"h":180},"createdAt":"2026-10-24T00:00:00Z"}"#
let legacyDoubt = try JSONDecoder().decode(Doubt.self, from: Data(legacyDoubtJSON.utf8))
assert(!legacyDoubt.isRough && legacyDoubt.rough == nil && legacyDoubt.isOpen)
let roughDoubtJSON = #"{"id":"d2","pageId":"p1","region":{"x":40,"y":300,"w":380,"h":220},"rough":{"sheetNumber":2,"region":{"x":40,"y":300,"w":380,"h":220},"textBoxes":[{"text":"Ka = 10^+10","x":55,"y":340,"w":210,"h":42,"alts":["Ka = 10^+10","Ka = 10^-10"],"confidence":0.62}]},"createdAt":"2026-10-24T00:00:00Z"}"#
let roughDoubt = try JSONDecoder().decode(Doubt.self, from: Data(roughDoubtJSON.utf8))
assert(roughDoubt.isRough && roughDoubt.rough?.sheetNumber == 2 && roughDoubt.rough?.textBoxes.first?.text == "Ka = 10^+10")
let roughRoundTrip = try JSONDecoder().decode(Doubt.self, from: JSONEncoder().encode(roughDoubt))
assert(roughRoundTrip == roughDoubt)
print("Doubt legacy and rough snapshot model decoding and round trip passed")
