import Foundation
import CryptoKit
import Darwin
@main struct FinalizationSmoke{
 static func main() throws {
    let root=URL(fileURLWithPath:CommandLine.arguments[1]),phase=CommandLine.arguments[2]
    let fm=FileManager.default,parts=root.appendingPathComponent("parts"),dest=root.appendingPathComponent("files")
    try fm.createDirectory(at:parts,withIntermediateDirectories:true)
    try fm.createDirectory(at:dest,withIntermediateDirectories:true)
    let idURL=root.appendingPathComponent("id")
    let id:UUID
    if fm.fileExists(atPath:idURL.path){id=UUID(uuidString:try String(contentsOf:idURL,encoding:.utf8))!}
    else{id=UUID();try Data(id.uuidString.utf8).write(to:idURL)}
    let a=parts.appendingPathComponent("part-0"),b=parts.appendingPathComponent("part-1")
    let expected=Data([1,2,3,4]),sum=SHA256.hash(data:expected).map{String(format:"%02x",$0)}.joined()
    let oldStage=dest.appendingPathComponent(".pablo-download-"+id.uuidString+".part")
    let collision=dest.appendingPathComponent("crash.bin")
    var job=LocalJob(id:id,source:"http://127.0.0.1/fixture",name:"crash.bin",folder:dest.path,status:.verifying)
    job.checksum=sum
    func assert(_ x:Bool,_ what:String)throws{if !x{throw NSError(domain:what,code:1)}}
    func abrupt(){_exit(0)}
    if phase.hasPrefix("crash"){
       try Data([1,2]).write(to:a);try Data([3,4]).write(to:b);try Data([99]).write(to:oldStage);try Data([98]).write(to:collision)
       var stageHook:(()->Void)?, readyHook:(()->Void)?, promotedHook:(()->Void)?
       if phase=="crash-stage"{
          stageHook={
              let marker=try! JSONDecoder().decode(FinalizationRecord.self,from:Data(contentsOf:LocalDownloadManager.journalURL(parts)))
              let h=try! FileHandle(forWritingTo:URL(fileURLWithPath:marker.stagingPath));try! h.write(contentsOf:Data([1]));try! h.synchronize();try! h.close();abrupt()
          }
       }else if phase=="crash-ready"{readyHook=abrupt}
       else if phase=="crash-promoted"{promotedHook=abrupt}
       _=try LocalDownloadManager.finishFile([a,b],job:job,afterStage:stageHook,afterJournal:readyHook,afterPromotion:promotedHook)
       throw NSError(domain:"expected abrupt exit",code:2)
    }
    let marker=try JSONDecoder().decode(FinalizationRecord.self,from:Data(contentsOf:LocalDownloadManager.journalURL(parts)))
    if phase=="recover-promoted" {
        let hidden=root.appendingPathComponent("disconnected")
        try fm.moveItem(at:dest,to:hidden)
        do{_ = try LocalDownloadManager.recoverFinalization(job:job,journalDirectory:parts);throw NSError(domain:"incorrect absent destination recovery",code:9)}
        catch let e as NSError where e.code==9{throw e}
        catch{}
        let exists=fm.fileExists(atPath:LocalDownloadManager.journalURL(parts).path)
        try assert(exists,"journal lost on disconnected destination")
        try fm.createDirectory(at:dest,withIntermediateDirectories:false)
        do{_ = try LocalDownloadManager.recoverFinalization(job:job,journalDirectory:parts);throw NSError(domain:"incorrect replacement destination recovery",code:9)}
        catch let e as NSError where e.code==9{throw e}
        catch{}
        try assert(fm.fileExists(atPath:LocalDownloadManager.journalURL(parts).path),"journal lost on replacement destination")
        try fm.removeItem(at:dest);try fm.moveItem(at:hidden,to:dest)
        print("PASS unavailable/replaced destination retained journal; recovered only original destination")
    }
    let result=try LocalDownloadManager.finishFile([a,b],job:job)
    let resultBytes=try Data(contentsOf:result.0),original=try Data(contentsOf:collision),legacy=try Data(contentsOf:oldStage)
    try assert(resultBytes==expected && result.1==sum,"correct result")
    try assert(original==Data([98]) && legacy==Data([99]),"existing files modified")
    try assert(!fm.fileExists(atPath:marker.stagingPath),"orphan not cleaned")
    if phase=="recover-promoted" || phase=="recover-ready"{try assert(result.0.path==marker.targetPath,"ready/promotion duplicated")}
    let outputs=try fm.contentsOfDirectory(at:dest,includingPropertiesForKeys:nil).filter{!$0.lastPathComponent.hasPrefix(".")}
    try assert(outputs.count==2,"duplicates")
    if let adopted=try LocalDownloadManager.recoverFinalization(job:job,journalDirectory:parts){try assert(adopted.0==result.0,"idempotent recovery")}
    else{throw NSError(domain:"missing durable journal",code:3)}
    print("PASS \(phase): recovered verified output without overwrite/duplicate")
 }
}
