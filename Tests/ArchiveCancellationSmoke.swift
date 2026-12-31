import Foundation
@main struct ArchiveCancellationSmoke {
 static func main() async throws {
  let root=URL(fileURLWithPath:CommandLine.arguments[1]),dest=root.appendingPathComponent("cancel-dest")
  try FileManager.default.createDirectory(at:dest,withIntermediateDirectories:false)
  let source=root.appendingPathComponent("cancel.zip"),fm=FileManager.default
  let worker=Task.detached(priority:.utility){try ArchiveExtractor.extract(source,to:dest)}
  var stageObserved=false
  for _ in 0..<2000{
    let names=try fm.contentsOfDirectory(atPath:dest.path)
    if names.contains(where:{$0.hasPrefix(".PabloDownload-")}){stageObserved=true;break}
    try await Task.sleep(for:.milliseconds(1))
  }
  guard stageObserved else{worker.cancel();throw NSError(domain:"No temporary staging observed",code:1)}
  worker.cancel()
  do{_ = try await worker.value;throw NSError(domain:"Unexpected promotion despite cancel",code:2)}
  catch is CancellationError{}
  guard try fm.contentsOfDirectory(atPath:dest.path).isEmpty else{throw NSError(domain:"Cancellation did not clean stage",code:3)}
  print("PASS cancellation during actual staging: no output or leftovers")
 }
}
