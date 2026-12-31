import Foundation
import CryptoKit
@main struct RecoveryQueueSmoke{
 @MainActor static func main() async throws{
    let root=URL(fileURLWithPath:CommandLine.arguments[1]),fm=FileManager.default
    let dest=root.appendingPathComponent("dest"),base=root.appendingPathComponent("queue")
    try fm.createDirectory(at:dest,withIntermediateDirectories:true)
    try fm.createDirectory(at:base,withIntermediateDirectories:true)
    let bytes=Data([1,2,3]),digest=SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
    var jobs:[LocalJob]=[]
    for name in ["cancel.bin","pause.bin","headers.bin","headers-ready.bin"]{
        let id=UUID(),dir=base.appendingPathComponent(id.uuidString)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        let part=dir.appendingPathComponent("part-0");try bytes.write(to:part)
        var job=LocalJob(id:id,source:"http://127.0.0.1:1/unreachable",name:name,folder:dest.path,status:.verifying)
        job.checksum=digest;job.requiresHeaders=name.hasPrefix("headers")
        if name=="headers-ready.bin"{
            let record=FinalizationRecord(version:2,jobID:id,stagingPath:part.path,stagingIdentity:FinalizationIdentity(part)!,copied:false,destinationIdentity:FinalizationIdentity(dest,directory:true)!,bytes:Int64(bytes.count),targetPath:dest.appendingPathComponent(name).path,digest:digest)
            try LocalSafety.durableWrite(JSONEncoder().encode(record),to:LocalDownloadManager.journalURL(dir))
        }else{_=try LocalDownloadManager.finishFile([part],job:job)}
        if name.hasPrefix("headers"){job.status = .paused}
        jobs.append(job)
    }
    try LocalSafety.durableWrite(JSONEncoder().encode(jobs),to:base.appendingPathComponent("queue.json"))
    let manager=LocalDownloadManager(base:base,folder:dest,preferences:false,notifications:false,monitorNetwork:false,initialNetwork:.offline)
    let cancel=jobs[0].id,pause=jobs[1].id,headers=jobs[2].id,ready=jobs[3].id
    manager.remove(cancel);manager.pause(pause);manager.resume(headers);manager.resume(ready)
    for _ in 0..<120{
        if manager.jobs.first(where:{$0.id==headers})?.status == .complete && manager.jobs.first(where:{$0.id==ready})?.status == .complete{break}
        try await Task.sleep(for:.milliseconds(50))
    }
    guard manager.jobs.first(where:{$0.id==cancel})?.status == .cancelled,manager.jobs.first(where:{$0.id==pause})?.status == .paused,
          manager.jobs.first(where:{$0.id==headers})?.status == .complete,manager.jobs.first(where:{$0.id==ready})?.status == .complete else{throw NSError(domain:"recovery queue lost user state",code:1)}
    guard try fm.contentsOfDirectory(atPath:dest.path).count == 4 else{throw NSError(domain:"duplicate output",code:2)}
    print("PASS queued recovery cancel/pause respected, private-header promoted AND ready-stage journals recovered offline without HTTP")
 }
}
