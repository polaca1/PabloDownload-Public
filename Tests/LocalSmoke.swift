import Foundation
import CryptoKit
@main struct Smoke {
 @MainActor static func main() async throws {
  let base=URL(fileURLWithPath:CommandLine.arguments[1]), port=CommandLine.arguments[2]
  let folder=base.appendingPathComponent("files")
  let manager=LocalDownloadManager(base:base.appendingPathComponent("queue"),folder:folder,preferences:false,notifications:false,monitorNetwork:false)
  let bytes=Data((0..<12288).flatMap{_ in (0..<256).map(UInt8.init)})
  let hash=SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
  func check(_ condition:Bool,_ message:String) throws {if !condition{throw NSError(domain:message,code:1)}}
  func add(_ path:String, _ name:String, _ sum:String, limit:Int=0, schedule:Date?=nil) throws -> UUID {
   var opt=LocalOptions(folder:folder);opt.name=name;opt.checksum=sum;opt.limitKB=limit;opt.scheduled=schedule
   try check(manager.enqueue(["http://127.0.0.1:\(port)/\(path)"],options:opt),"enqueue")
   return manager.jobs.first!.id
  }
  func job(_ id:UUID)->LocalJob {manager.jobs.first{$0.id==id}!}
  func awaitState(_ id:UUID,_ state:LocalState) async throws ->LocalJob {
   for _ in 0..<900 {
    let j=job(id)
    if j.status==state{return j}
    if j.status == .error{throw NSError(domain:j.error ?? "download error",code:2)}
    try await Task.sleep(for:.milliseconds(50))
   }
   throw NSError(domain:"timeout \(job(id).status)",code:3)
  }
  func verify(_ id:UUID) async throws {
   let j=try await awaitState(id,.complete)
   let actual=try Data(contentsOf:j.result!)
   try check(actual==bytes,"content mismatch")
   try check(j.checksumActual==hash,"checksum mismatch")
   print("PASS \(j.name) \(actual.count) bytes")
  }
  let first=try add("range.bin","fixture.bin",hash)
  try await verify(first)
  let second=try add("single.bin","fixture.bin",hash)
  try await verify(second)
  try check(job(first).result != job(second).result,"collision")
  let third=try add("ignore.bin","fallback.bin",hash)
  try await verify(third)
  let slow=try add("slow.bin","resume.bin",hash,limit:2048)
  for _ in 0..<100 {if job(slow).bytes>0{break};try await Task.sleep(for:.milliseconds(40))}
  manager.pause(slow)
  try check(job(slow).status == .paused,"pause")
  try await Task.sleep(for:.milliseconds(200))
  manager.resume(slow)
  try await verify(slow)
  let bad=try add("single.bin","bad.bin",String(repeating:"0",count:64))
  _=try await awaitState(bad,.error)
  try check(job(bad).result==nil,"wrong hash promoted")
  let future=try add("single.bin","scheduled.bin",hash,schedule:Date().addingTimeInterval(1.5))
  try check(job(future).status == .scheduled,"schedule")
  try await verify(future)
  for name in ["wrong-offset","wrong-length","wrong-total","changed","absent","missing-get","gzip","multipart","416"]{
   let id=try add(name+".bin",name+".bin",hash)
   try await verify(id)
  }
  let blocked=try add("single.bin","policy.bin",hash,schedule:Date().addingTimeInterval(0.5))
  manager.networkPolicy = .wifiOnly
  _ = try await awaitState(blocked,.waitingPolicy)
  manager.pause(blocked)
  manager.networkPolicy = .any
  try await Task.sleep(for:.milliseconds(200))
  try check(job(blocked).status == .paused,"policy released manual pause")
  manager.resume(blocked);try await verify(blocked)
  let markerBase=base.appendingPathComponent("checkpoint")
  try Data([1,2,3,4]).write(to:markerBase)
  try LocalSafety.durableWrite(Data("2".utf8),to:LocalSafety.checkpoint(markerBase))
  let committed=try LocalSafety.durableOffset(markerBase,maximum:4)
  try check(committed==2 && LocalSafety.bytes(markerBase)==2,"checkpoint tail not truncated")
  let reopened=LocalDownloadManager(base:base.appendingPathComponent("queue"),folder:folder,preferences:false,notifications:false,monitorNetwork:false)
  try check(reopened.jobs.count==16,"persistence")
  let legacyBase=base.appendingPathComponent("legacy")
  try FileManager.default.createDirectory(at:legacyBase,withIntermediateDirectories:true)
  let encoded=try Data(contentsOf:base.appendingPathComponent("queue/queue.json"))
  let old=try JSONSerialization.jsonObject(with:encoded) as! [[String:Any]]
  let oldSchema=old.map{ item -> [String:Any] in var j=item;j.removeValue(forKey:"segments");return j}
  try JSONSerialization.data(withJSONObject:oldSchema).write(to:legacyBase.appendingPathComponent("queue.json"))
  let legacy=LocalDownloadManager(base:legacyBase,folder:folder,preferences:false,notifications:false,monitorNetwork:false)
  try check(legacy.jobs.count==16 && Set(legacy.jobs.map(\.id))==Set(reopened.jobs.map(\.id)),"legacy migration")
  let policyBase=base.appendingPathComponent("policy-live")
  let live=LocalDownloadManager(base:policyBase,folder:folder,preferences:false,notifications:false,monitorNetwork:false,initialNetwork:.init(availability:.available,link:.wifi,expensive:false,constrained:false))
  live.maxConcurrent=1
  var slowOptions=LocalOptions(folder:folder);slowOptions.limitKB=128;slowOptions.name="policy-active.bin"
  try check(live.enqueue(["http://127.0.0.1:\(port)/slow.bin"],options:slowOptions),"active enqueue")
  try check(live.enqueue(["http://127.0.0.1:\(port)/single.bin"],options:slowOptions),"queued enqueue")
  for _ in 0..<100{if live.jobs.last?.bytes ?? 0>0{break};try await Task.sleep(for:.milliseconds(50))}
  let writes=live.persistenceWrites
  try await Task.sleep(for:.seconds(1.3))
  try check(live.persistenceWrites==writes,"saturated queue fsync repeated")
  live.networkPolicy = .unmetered
  try check(live.jobs.last?.status == .waiting,"transport change didn't invalidate active worker")
  for _ in 0..<100{if live.jobs.last?.status == .active{break};try await Task.sleep(for:.milliseconds(50))}
  try check(live.jobs.last?.status == .active,"policy generation did not resume")
  for j in live.jobs{live.pause(j.id)}
  let permit=TransportPermit();permit.invalidate();try check(!permit.whileValid({fatalError("stale policy executed")}),"invalidated permit")
  print("PASS pause/resume, collision, fallback, checksum rejection, schedule, persistence, legacy migration, transport invalidation, saturated queue")
 }
}
