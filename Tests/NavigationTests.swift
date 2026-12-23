import Foundation
@main struct Check {
 @MainActor static func main() {
  let m = PlayerModel(auth: SpotifyAuth(), service: FixtureService(), fixture: true)
  m.collections = (0..<20).map {
   MusicCollection(id: "spotify:playlist:\($0)", name: "Playlist a \($0)", kind: .playlist, imageURL: nil, count: nil)
  }
  m.scCollections = (0..<15).map {
   MusicCollection(id: "soundcloud:playlist:\($0)", name: "Cloud a \($0)", kind: .playlist, imageURL: nil, count: nil, owner: nil, provider: "soundcloud")
  }
  m.extras = []
  let ids = Set(m.everything.map(\.id))
  precondition(m.visible.count == ids.count)
  precondition(Set(m.visible.map(\.id)) == ids)
  precondition(m.visible.prefix(6).filter { $0.source == .soundcloud }.count == 3)
  for i in 1..<m.visible.count { m.moveSelection(1); precondition(m.selection == i) }
  m.moveSelection(1); precondition(m.selection == m.visible.count - 1)
  for i in stride(from: m.visible.count-2, through: 0, by: -1) { m.moveSelection(-1); precondition(m.selection == i) }
  m.moveSelection(-1); precondition(m.selection == 0)
  m.filter = "a"
  let expected = Recents.matching(m.ordered, query: "a")
  precondition(m.visible.count > 6 && m.visible.map(\.id) == expected.map(\.id))
  for i in 1..<m.visible.count { m.moveSelection(1); precondition(m.selection == i) }
  m.filter = "NO-MATCH-848204820"; precondition(m.visible.isEmpty && m.selection == 0)
  m.moveSelection(1); precondition(m.selection == 0)
  m.filter = ""; precondition(m.selection == 0 && m.visible.count == ids.count)
  print("PASS: \(ids.count) fixture collections reachable with Down/Up, search beyond six, bounds and filter reset")
 }
}
