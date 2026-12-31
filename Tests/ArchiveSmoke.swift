import Foundation
@main struct ArchiveSmoke {
 static func main() throws {
    let source=URL(fileURLWithPath:CommandLine.arguments[1]), dest=source.appendingPathComponent("dest")
    try FileManager.default.createDirectory(at:dest,withIntermediateDirectories:false)
    func expect(_ test:Bool,_ message:String) throws {if !test{throw NSError(domain:message,code:1)}}
    for name in ["good.zip","good.tar","good.tar.gz"] {
      let u=source.appendingPathComponent(name)
      try expect(ArchiveExtractor.supports(u),"support "+name)
      let out=try ArchiveExtractor.extract(u,to:dest)
      try expect(try String(contentsOf:out.appendingPathComponent("sub/file.txt"),encoding:.utf8)=="Pablo test","content "+name)
      print("PASS "+name)
    }
    let oldNames=Set(try FileManager.default.contentsOfDirectory(atPath:dest.path))
    let repeated=try ArchiveExtractor.extract(source.appendingPathComponent("good.zip"),to:dest)
    try expect(!oldNames.contains(repeated.lastPathComponent) && oldNames.isSubset(of:Set(try FileManager.default.contentsOfDirectory(atPath:dest.path))),"no replacement collision")
    print("PASS atomic no-replace")
    let before=Set(try FileManager.default.contentsOfDirectory(atPath:dest.path))
    func reject(_ name:String,_ limits:ArchiveExtractor.Limits=ArchiveExtractor.Limits()) throws {
      do { let out=try ArchiveExtractor.extract(source.appendingPathComponent(name),to:dest,limits:limits)
        throw NSError(domain:"UNEXPECTED SUCCESS "+out.path,code:9)
      } catch let e as NSError where e.code==9 {throw e}
      catch { print("PASS rejected "+name) }
      try expect(Set(try FileManager.default.contentsOfDirectory(atPath:dest.path))==before,"cleanup "+name)
    }
    for name in ["traverse.zip","absolute.zip","ads.zip","windows.zip","case.zip","unicode.zip","prefix.zip","symlink.tar","hardlink.tar","corrupt.zip","windows.tar","ads.tar","traverse.tar","nul.zip","truncated.zip","encrypted.zip","link.zip"] {try reject(name)}
    var limited=ArchiveExtractor.Limits(); limited.file=100
    try reject("oversized.zip",limited)
    limited=ArchiveExtractor.Limits();limited.entries=5
    try reject("many.zip",limited)
    limited=ArchiveExtractor.Limits();limited.ratio=1;limited.ratioFloor=0
    try reject("oversized.zip",limited)
    limited=ArchiveExtractor.Limits();limited.reserve=Int64.max
    try reject("good.zip",limited)
    let link=source.appendingPathComponent("dest-link")
    try FileManager.default.createSymbolicLink(at:link,withDestinationURL:dest)
    do {
      _ = try ArchiveExtractor.extract(source.appendingPathComponent("good.zip"),to:link)
      throw NSError(domain:"UNEXPECTED symlink destination",code:9)
    } catch let e as NSError where e.code==9 {throw e}
      catch {print("PASS refused destination symlink")}
    print("ALL ARCHIVE TESTS PASS")
 }
}
