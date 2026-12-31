import Foundation
import Combine
import CryptoKit
@main struct ProgressSmoke{
 @MainActor static func main() async throws{
    let root=URL(fileURLWithPath:CommandLine.arguments[1]),port=CommandLine.arguments[2],fm=FileManager.default
    let dest=root.appendingPathComponent("dest"),base=root.appendingPathComponent("queue")
    let id=UUID(),dir=base.appendingPathComponent(id.uuidString)
    try fm.createDirectory(at:dest,withIntermediateDirectories:true)
    try fm.createDirectory(at:dir,withIntermediateDirectories:true)
    let data=Data((0..<12288).flatMap{_ in (0..<256).map(UInt8.init)}),chunk=1048576
    let p=dir.appendingPathComponent("part-0");try data.prefix(chunk).write(to:p)
    try LocalSafety.durableWrite(Data(String(chunk).utf8),to:LocalSafety.checkpoint(p))
    var job=LocalJob(id:id,source:"http://127.0.0.1:\(port)/slow.bin",name:"resumed.bin",folder:dest.path,status:.paused)
    job.total=Int64(data.count);job.bytes=Int64(chunk);job.connections=8;job.partCount=3;job.validator="\"test-v1\"";job.validatorHeader="ETag";job.limitKB=512
    job.checksum=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    try LocalSafety.durableWrite(JSONEncoder().encode([job]),to:base.appendingPathComponent("queue.json"))
    let manager=LocalDownloadManager(base:base,folder:dest,preferences:false,notifications:false,monitorNetwork:false)
    var samples:[Date]=[],last=Int64(chunk),observedCount=false
    let sub=manager.$jobs.sink{ jobs in
        guard let j=jobs.first,j.status == .active else{return}
        if j.segments?.count==3 && j.activeConnections==2 {observedCount=true}
        if j.bytes>last{last=j.bytes;samples.append(Date())}
    }
    manager.resume(id)
    for _ in 0..<600 {if manager.jobs.first?.status.finished==true{break};try await Task.sleep(for:.milliseconds(50))}
    let final=manager.jobs.first!
    guard final.status == .complete,observedCount,final.segments?.allSatisfy({$0.total==$0.received})==true,samples.count>2 else{throw NSError(domain:"Incorrect segment progress or connection count",code:1)}
    guard zip(samples,samples.dropFirst()).allSatisfy({$1.timeIntervalSince($0)>=0.23}) else{throw NSError(domain:"Progress published faster than four updates/sec",code:2)}
    let output=try Data(contentsOf:final.result!);guard output==data else{throw NSError(domain:"resumed bad bytes",code:3)}
    withExtendedLifetime(sub){}
    print("PASS actual resumed checkpoint active=2, all completed, aggregate update intervals >=0.23s")
 }
}
