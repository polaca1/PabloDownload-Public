import Foundation
import Darwin
import SwiftUI
import CryptoKit
import Network
import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum LocalState:String,Codable {
    case waiting, active, paused, complete, error, cancelled, scheduled, waitingNetwork, waitingPolicy, verifying
    var title:String {
        switch self{case .waiting:return "En cola";case .active:return "Descargando";case .paused:return "Pausada";case .complete:return "Completada";case .error:return "Error";case .cancelled:return "Cancelada";case .scheduled:return "Programada";case .waitingNetwork:return "Esperando conexión";case .waitingPolicy:return "Esperando condiciones";case .verifying:return "Verificando"}
    }
    var finished:Bool{self == .complete || self == .cancelled || self == .error}
}
enum LocalChecksum:String,CaseIterable,Identifiable,Codable{
    case sha256="SHA-256",sha1="SHA-1",md5="MD5"
    var id:String{rawValue}
    var length:Int{self == .sha256 ? 64 : self == .sha1 ? 40 : 32}
}
struct LocalJob:Identifiable,Codable{
    let id:UUID
    var source:String
    var name:String
    var folder:String
    var status:LocalState
    var total:Int64=0
    var bytes:Int64=0
    var rate:Int64=0
    var connections:Int=8
    var activeConnections:Int=0
    var limitKB:Int=0
    var checksumType:LocalChecksum = .sha256
    var checksum:String=""
    var checksumActual:String?
    var resultPath:String?
    var error:String?
    var scheduled:Date?
    var validator:String?
    var validatorHeader:String?
    var partCount:Int=0
    var requiresHeaders:Bool=false
    var segments:[LocalSegmentDisplay]?
    var progress:Double{total>0 ? min(1,max(0,Double(bytes)/Double(total))):0}
    var label:String{status.title}
    var result:URL?{resultPath.map{URL(fileURLWithPath:$0)}}
}
struct LocalSegmentDisplay:Codable,Identifiable { let id:Int; let total:Int64; var received:Int64 }
struct LocalOptions{
    var connections=8
    var limitKB=0
    var checksumType:LocalChecksum = .sha256
    var checksum=""
    var name=""
    var folder:URL
    var scheduled:Date?
    var headers:[String:String]=[:]
}
private struct DownloadProbe{
    var size:Int64
    var validator:String?
    var validatorHeader:String?
    var acceptsRange:Bool
    var name:String?
}
private struct Segment:Sendable {
    let index:Int
    let start:Int64
    let end:Int64
    var length:Int64{end-start+1}
}
private struct SegmentRejected:LocalizedError{
    var errorDescription:String?{"El servidor no permite reanudar segmentos de forma segura."}
}
private struct TransferFailure:LocalizedError {
    let message:String
    var errorDescription:String?{message}
}
enum LocalSafety{
    static func validURL(_ value:String)->URL? {
        guard let u=URL(string:value.trimmingCharacters(in:.whitespacesAndNewlines)), ["http","https"].contains(u.scheme?.lowercased() ?? ""),u.host != nil,u.user == nil,u.password == nil else{return nil}
        return u
    }
    static func sameOrigin(_ a:URL?,_ b:URL?)->Bool{
        guard let a,let b else{return false}
        let ap=a.port ?? (a.scheme=="https" ? 443:80), bp=b.port ?? (b.scheme=="https" ? 443:80)
        return a.scheme?.lowercased()==b.scheme?.lowercased() && a.host?.lowercased()==b.host?.lowercased() && ap==bp
    }
    static func safeName(_ input:String)->String{
        let last=input.replacingOccurrences(of:"\\",with:"/").split(separator:"/").last.map(String.init) ?? ""
        let clean=String(last.unicodeScalars.filter{!CharacterSet.controlCharacters.contains($0)}).trimmingCharacters(in:.whitespacesAndNewlines)
        return clean.isEmpty || clean=="." || clean==".." ? "descarga" : String(clean.prefix(180))
    }
    static func uniqueURL(_ folder:URL,_ name:String)->URL{
        let safe=safeName(name)
        var candidate=folder.appendingPathComponent(safe),i=2
        let stem=(safe as NSString).deletingPathExtension, ext=(safe as NSString).pathExtension
        while FileManager.default.fileExists(atPath:candidate.path){
            candidate=folder.appendingPathComponent(stem+" ("+String(i)+")"+(ext.isEmpty ? "":"."+ext));i+=1
        }
        return candidate
    }
    static func configuration(_ policy:DownloadNetworkPolicy = .any)->URLSessionConfiguration{
        let c=URLSessionConfiguration.ephemeral
        c.httpCookieStorage=nil;c.httpShouldSetCookies=false;c.urlCredentialStorage=nil
        c.timeoutIntervalForRequest=45;c.timeoutIntervalForResource=8*3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost=32
        if policy == .wifiOnly || policy == .wifiOrEthernet{c.allowsCellularAccess=false}
        if policy == .unmetered{c.allowsExpensiveNetworkAccess=false;c.allowsConstrainedNetworkAccess=false}
        return c
    }
    static func request(_ url:URL,headers:[String:String],method:String="GET")->URLRequest{
        var r=URLRequest(url:url);r.httpMethod=method;r.httpShouldHandleCookies=false
        for (k,v) in headers{r.setValue(v,forHTTPHeaderField:k)}
        r.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        return r
    }
    static func bytes(_ u:URL)->Int64{(try? FileManager.default.attributesOfItem(atPath:u.path)[.size] as? NSNumber)?.int64Value ?? 0}
    static func checkpoint(_ part:URL)->URL{part.appendingPathExtension("offset")}
    static func durableWrite(_ data:Data,to url:URL)throws {
        try data.write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        let h=try FileHandle(forWritingTo:url);try h.synchronize();try h.close()
        try syncDirectory(url.deletingLastPathComponent())
    }
    static func syncDirectory(_ directory:URL)throws{
        let fd=open(directory.path,O_RDONLY|O_DIRECTORY|O_CLOEXEC)
        guard fd>=0 else{throw TransferFailure(message:"No se pudo verificar el directorio de recuperación.")}
        defer{close(fd)}
        guard fsync(fd)==0 else{throw TransferFailure(message:"El volumen no permite sincronizar el directorio de forma segura.")}
    }
    static func durableOffset(_ p:URL,maximum:Int64)throws->Int64 {
        let marker=checkpoint(p), actual=bytes(p)
        let recorded=(try? Data(contentsOf:marker)).flatMap{String(data:$0,encoding:.utf8)}.flatMap{Int64($0)} ?? 0
        guard recorded>=0,recorded<=maximum,actual>=recorded else{discard(p);discard(marker);return 0}
        if actual>recorded{let h=try FileHandle(forWritingTo:p);try h.truncate(atOffset:UInt64(recorded));try h.synchronize();try h.close()}
        return recorded
    }
    static func discard(_ url:URL){if FileManager.default.fileExists(atPath:url.path){try? FileManager.default.removeItem(at:url)}}
}
// A destination file is adopted only if the journal identifies the same regular inode.
struct FinalizationIdentity:Codable,Equatable {
    let device:Int64;let inode:UInt64
    init?(_ u:URL,directory:Bool=false){var statBuffer=stat();guard lstat(u.path,&statBuffer)==0,statBuffer.st_mode&S_IFMT==(directory ? S_IFDIR:S_IFREG) else{return nil};device=Int64(statBuffer.st_dev);inode=UInt64(statBuffer.st_ino)}
    static func inspect(_ u:URL)throws->FinalizationIdentity?{
        var st=stat()
        if lstat(u.path,&st) != 0{if errno==ENOENT{return nil};throw TransferFailure(message:"No se pudo verificar el archivo de recuperación. Conserva el diario.")}
        return FinalizationIdentity(u)
    }
}
struct FinalizationRecord:Codable {
    let version:Int
    let jobID:UUID
    let stagingPath:String
    let stagingIdentity:FinalizationIdentity
    let copied:Bool
    let destinationIdentity:FinalizationIdentity
    let bytes:Int64
    var targetPath:String?
    var digest:String?
}
final class TransportPermit:@unchecked Sendable{
    private let lock=NSLock()
    private var valid=true
    func invalidate(){lock.lock();valid=false;lock.unlock()}
    func whileValid(_ work:()->Void)->Bool{lock.lock();defer{lock.unlock()};guard valid else{return false};work();return true}
    var isValid:Bool{lock.lock();defer{lock.unlock()};return valid}
}
private class SafeHTTP:NSObject,URLSessionTaskDelegate,@unchecked Sendable{
    let origin:URL
    let hasHeaders:Bool
    let permit:TransportPermit
    init(_ url:URL,headers:[String:String],permit:TransportPermit){origin=url;hasHeaders = !headers.isEmpty;self.permit=permit}
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void){
        guard let dest=request.url,LocalSafety.validURL(dest.absoluteString) != nil else{completionHandler(nil);return}
        if origin.scheme=="https" && dest.scheme != "https"{completionHandler(nil);return}
        if hasHeaders && !LocalSafety.sameOrigin(origin,dest){completionHandler(nil);return}
        var clean=request;clean.httpShouldHandleCookies=false;clean.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        if request.value(forHTTPHeaderField:"Range") != nil && !LocalSafety.sameOrigin(origin,dest){completionHandler(nil);return}
        if !LocalSafety.sameOrigin(origin,dest){
            for k in ["Authorization","Proxy-Authorization","Cookie","Referer","User-Agent"]{clean.setValue(nil,forHTTPHeaderField:k)}
        }
        if !permit.whileValid({completionHandler(clean)}){completionHandler(nil)}
    }
}
private final class StreamTransfer:SafeHTTP,URLSessionDataDelegate,@unchecked Sendable{
    let target:URL
    let segment:Segment?
    let total:Int64
    let validator:String?
    let validatorHeader:String?
    let initial:Int64
    let rateLimit:Int64
    let networkPolicy:DownloadNetworkPolicy
    private let progress:@Sendable(Int64)->Void
    private var file:FileHandle?
    private var received:Int64=0
    private var expected:Int64?
    private var error:Error?
    private var suggested:String?
    private var lastProgress=Date.distantPast
    private var lastCheckpoint=Date.distantPast
    private var lastRateStart=Date()
    private var session:URLSession?
    private var task:URLSessionDataTask?
    private var continuation:CheckedContinuation<String?,Error>?
    private let lock=NSLock()
    private var cancelled=false
    init(url:URL,headers:[String:String],target:URL,segment:Segment?,total:Int64,validator:String?,validatorHeader:String?,initial:Int64,rateLimit:Int64,networkPolicy:DownloadNetworkPolicy,permit:TransportPermit,progress:@escaping @Sendable(Int64)->Void){
        self.target=target;self.segment=segment;self.total=total;self.validator=validator;self.validatorHeader=validatorHeader;self.initial=initial;self.rateLimit=rateLimit;self.networkPolicy=networkPolicy;self.progress=progress
        super.init(url,headers:headers,permit:permit)
    }
    func start(_ request:URLRequest) async throws -> String?{
        try await withTaskCancellationHandler(operation:{
            try await withCheckedThrowingContinuation{cont in
                lock.lock()
                if cancelled{lock.unlock();cont.resume(throwing:CancellationError());return}
                continuation=cont
                session=URLSession(configuration:LocalSafety.configuration(networkPolicy),delegate:self,delegateQueue:nil)
                task=session!.dataTask(with:request)
                if !permit.whileValid({task?.resume()}){
                    let invalidSession=session
                    continuation=nil;task=nil;session=nil;lock.unlock()
                    invalidSession?.invalidateAndCancel()
                    cont.resume(throwing:CancellationError());return
                }
                lock.unlock()
            }
        },onCancel:{
            self.lock.lock();self.cancelled=true;self.task?.cancel();self.lock.unlock()
        })
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping(URLSession.ResponseDisposition)->Void){
        do{
            guard let http=response as? HTTPURLResponse else{throw TransferFailure(message:"Respuesta HTTP no válida.")}
            if let segment{
                let begin=segment.start+initial
                let range="bytes \(begin)-\(segment.end)/\(total)"
                guard http.statusCode==206,http.url==origin,http.value(forHTTPHeaderField:"Content-Range")?.lowercased()==range,
                      (http.value(forHTTPHeaderField:"Content-Encoding") ?? "identity").lowercased()=="identity",
                      let validator,let validatorHeader,http.value(forHTTPHeaderField:validatorHeader)==validator,
                      !(http.value(forHTTPHeaderField:"Content-Type") ?? "").lowercased().hasPrefix("multipart/"),
                      response.expectedContentLength < 0 || response.expectedContentLength == segment.length-initial else{throw SegmentRejected()}
                expected=segment.length-initial
            }else{
                guard http.statusCode==200 else{throw TransferFailure(message:"El servidor devolvió HTTP \(http.statusCode).")}
                let encoding=http.value(forHTTPHeaderField:"Content-Encoding") ?? "identity"
                if encoding.lowercased()=="identity",response.expectedContentLength >= 0 {expected=response.expectedContentLength}
            }
            suggested=response.suggestedFilename
            if !FileManager.default.fileExists(atPath:target.path){
                guard FileManager.default.createFile(atPath:target.path,contents:nil,attributes:[.posixPermissions:0o600]) else{throw TransferFailure(message:"No se puede crear el temporal.")}
            }
            file=try FileHandle(forWritingTo:target)
            if initial>0 {try file?.seek(toOffset:UInt64(initial))}
            else{try file?.truncate(atOffset:0)}
            lastRateStart=Date()
            completionHandler(.allow)
        }catch{self.error=error;completionHandler(.cancel)}
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data){
        do{
            if let expected,received+Int64(data.count)>expected{throw SegmentRejected()}
            try file?.write(contentsOf:data);received+=Int64(data.count)
            let now=Date()
            if segment != nil && now.timeIntervalSince(lastCheckpoint)>1{try commitOffset();lastCheckpoint=now}
            if now.timeIntervalSince(lastProgress)>0.25{lastProgress=now;progress(initial+received)}
            if rateLimit>0{
                // Cap bytes/second without blocking the main actor or accumulating file contents in RAM.
                let due=Double(received)/Double(rateLimit)
                var rest=due-Date().timeIntervalSince(lastRateStart)
                while rest>0{
                    lock.lock();let stop=cancelled;lock.unlock()
                    if stop{return}
                    Thread.sleep(forTimeInterval:min(rest,0.10));rest=due-Date().timeIntervalSince(lastRateStart)
                }
            }
        }catch{self.error=error;dataTask.cancel()}
    }
    private func commitOffset()throws{
        guard segment != nil,let file else{return}
        try file.synchronize()
        try LocalSafety.durableWrite(Data(String(initial+received).utf8),to:LocalSafety.checkpoint(target))
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError networkError:Error?){
        do{try commitOffset();try file?.close()}catch{self.error = self.error ?? error}
        file=nil
        progress(initial+received)
        let failure=error ?? networkError ?? (expected.map{$0 != received} == true ? TransferFailure(message:"Archivo incompleto. Puedes reintentar.") : nil)
        lock.lock();let cont=continuation;continuation=nil;self.task=nil;self.session=nil;lock.unlock()
        session.finishTasksAndInvalidate()
        if let failure{cont?.resume(throwing:failure)}else{cont?.resume(returning:suggested)}
    }
}

@MainActor final class LocalDownloadManager:ObservableObject{
    @Published private(set) var jobs:[LocalJob]=[]
    @Published var maxConcurrent:Int=2 {didSet{if persistPreferences{UserDefaults.standard.set(maxConcurrent,forKey:"localConcurrent")};pump()}}
    @Published var defaultConnections:Int=8 {didSet{if persistPreferences{UserDefaults.standard.set(defaultConnections,forKey:"localConnections")}}}
    @Published var defaultLimit:Int=0 {didSet{if persistPreferences{UserDefaults.standard.set(defaultLimit,forKey:"localSpeedLimit")}}}
    @Published var pauseLowPower:Bool=false {didSet{if persistPreferences{UserDefaults.standard.set(pauseLowPower,forKey:"localPauseLowPower")};pump()}}
    @Published var networkPolicy:DownloadNetworkPolicy = .any {didSet{if persistPreferences{UserDefaults.standard.set(networkPolicy.rawValue,forKey:"localNetworkPolicy")};if oldValue != networkPolicy{invalidateTransport()};pump()}}
    @Published var batteryPolicyEnabled=false {didSet{if persistPreferences{UserDefaults.standard.set(batteryPolicyEnabled,forKey:"localBatteryPolicy")};pump()}}
    @Published var batteryThreshold=20 {didSet{if persistPreferences{UserDefaults.standard.set(batteryThreshold,forKey:"localBatteryThreshold")};pump()}}
    @Published private(set) var policyReasons:[DownloadPolicyWait]=[]
    private var networkSnapshot:DownloadNetworkSnapshot = .unknown
    private var policyEvaluator=DownloadPolicyEvaluator()
    private var lastBattery:DownloadBatterySnapshot = .unknown
    private var transportPermit=TransportPermit()
    private(set) var persistenceWrites=0
    @Published private(set) var networkOK=true
    @Published var error:String?
    let base:URL
    let defaultFolder:URL
    private let persistPreferences:Bool
    private let notifications:Bool
    private var workers:[UUID:Task<Void,Never>]=[:]
    private var headers:[UUID:[String:String]]=[:]
    private var segmentProgress:[UUID:[Int:Int64]]=[:]
    private var generations:[UUID:UUID]=[:]
    private var speedSamples:[UUID:(Int64,Date)]=[:]
    private var lastProgressPublish:[UUID:Date]=[:]
    private var timer:Task<Void,Never>?
    private let monitor=NWPathMonitor()
    var totalSpeed:Int64{jobs.filter{$0.status == .active}.reduce(0){$0+$1.rate}}
    var activeCount:Int{jobs.filter{!$0.status.finished}.count}
    init(base:URL?=nil,folder:URL?=nil,preferences:Bool=true,notifications:Bool=true,monitorNetwork:Bool=true,initialNetwork:DownloadNetworkSnapshot = .unknown){
        let fm=FileManager.default
        self.base=base ?? fm.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("PabloDownload Public/Local",isDirectory:true)
        #if os(macOS)
        defaultFolder=folder ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads",isDirectory:true)
        #else
        defaultFolder=folder ?? fm.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("Downloads",isDirectory:true)
        #endif
        persistPreferences=preferences;self.notifications=notifications;networkSnapshot=initialNetwork
        if preferences{
            maxConcurrent=max(1,min(4,UserDefaults.standard.object(forKey:"localConcurrent") as? Int ?? 2))
            defaultConnections=max(1,min(32,UserDefaults.standard.object(forKey:"localConnections") as? Int ?? 8))
            defaultLimit=max(0,UserDefaults.standard.integer(forKey:"localSpeedLimit"))
            pauseLowPower=UserDefaults.standard.bool(forKey:"localPauseLowPower")
            networkPolicy=DownloadNetworkPolicy(rawValue:UserDefaults.standard.string(forKey:"localNetworkPolicy") ?? "") ?? .any
            batteryPolicyEnabled=UserDefaults.standard.bool(forKey:"localBatteryPolicy")
            batteryThreshold=max(5,min(50,UserDefaults.standard.object(forKey:"localBatteryThreshold") as? Int ?? 20))
        }
        try? fm.createDirectory(at:self.base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try? fm.createDirectory(at:defaultFolder,withIntermediateDirectories:true)
        if let data=try? Data(contentsOf:self.base.appendingPathComponent("queue.json")),let values=try? JSONDecoder().decode([LocalJob].self,from:data){
            jobs=values.map{job in
                var j=job;j.rate=0;j.activeConnections=0
                if [.active,.verifying,.waitingNetwork,.waitingPolicy].contains(j.status){let hasJournal=FileManager.default.fileExists(atPath:self.base.appendingPathComponent(j.id.uuidString).appendingPathComponent("finalization.json").path);j.status=j.requiresHeaders && !hasJournal ? .paused : .waiting}
                return j
            }
        }
        if monitorNetwork{
            monitor.pathUpdateHandler={ [weak self] path in
                Task{@MainActor in
                    guard let self else{return}
                    self.networkOK=path.status == .satisfied
                    self.networkSnapshot=DownloadNetworkSnapshot(path:path)
                    self.pump()
                }
            }
            monitor.start(queue:DispatchQueue(label:"PabloDownload.network",qos:.utility))
        }
        timer=Task{[weak self] in
            while !Task.isCancelled{
                try? await Task.sleep(for:.seconds(1))
                guard let self else{return}
                self.tick()
            }
        }
        pump()
    }
    deinit{monitor.cancel();timer?.cancel()}
    private func invalidateTransport(){
        transportPermit.invalidate();transportPermit=TransportPermit()
        var changed=false
        for j in jobs where j.status == .active && !hasFinalizationJournal(j.id){
            update(j.id){$0.status = .waiting;$0.rate=0;$0.activeConnections=0}
            workers[j.id]?.cancel();changed=true
        }
        if changed{save()}
    }
    private func refreshPolicy(){
        if batteryPolicyEnabled{lastBattery=DownloadBatterySnapshot.current()}
        let settings=DownloadPolicySettings(network:networkPolicy,batteryEnabled:batteryPolicyEnabled,batteryThreshold:batteryThreshold,pauseLowPower:pauseLowPower)
        let conditions=DownloadConditions(network:networkSnapshot,battery:lastBattery,lowPower:ProcessInfo.processInfo.isLowPowerModeEnabled)
        let reasons=policyEvaluator.reasons(settings:settings,conditions:conditions)
        if policyReasons != reasons {if !reasons.isEmpty{transportPermit.invalidate();transportPermit=TransportPermit()};policyReasons=reasons}
        var changed=false
        if !reasons.isEmpty{
            for j in jobs where (j.status == .active || j.status == .waiting) && !hasFinalizationJournal(j.id){
                update(j.id){$0.status = .waitingPolicy;$0.rate=0;$0.activeConnections=0}
                workers[j.id]?.cancel();changed=true
            }
        }else{
            for j in jobs where j.status == .waitingPolicy || j.status == .waitingNetwork{
                update(j.id){$0.status = .waiting};changed=true
            }
        }
        for j in jobs where (j.status == .waitingPolicy || j.status == .waitingNetwork) && hasFinalizationJournal(j.id){update(j.id){$0.status = .waiting};changed=true}
        if changed{save()}
    }
    private func checkPolicy()throws->(DownloadNetworkPolicy,TransportPermit){
        refreshPolicy()
        guard policyReasons.isEmpty else{throw CancellationError()}
        try Task.checkCancellation();return (networkPolicy,transportPermit)
    }
    private func tick(){
        var dueChanged=false
        for j in jobs where j.status == .scheduled && (j.scheduled ?? .distantPast)<=Date(){update(j.id){$0.status = .waiting};dueChanged=true}
        if dueChanged{save()}
        for j in jobs where j.status == .active{
            let now=Date()
            publishProgress(j.id,now:now)
            let currentBytes=jobs.first(where:{$0.id==j.id})?.bytes ?? j.bytes
            if let sample=speedSamples[j.id]{
                let elapsed=now.timeIntervalSince(sample.1)
                if elapsed>0.5{update(j.id){$0.rate=max(0,Int64(Double(currentBytes-sample.0)/elapsed))};speedSamples[j.id]=(currentBytes,now)}
            }else{speedSamples[j.id]=(currentBytes,now)}
        }
        pump()
    }
    private func folder(_ id:UUID)->URL{base.appendingPathComponent(id.uuidString,isDirectory:true)}
    private func hasFinalizationJournal(_ id:UUID)->Bool{FileManager.default.fileExists(atPath:Self.journalURL(folder(id)).path)}
    private func part(_ id:UUID,_ index:Int)->URL{folder(id).appendingPathComponent("part-\(index)")}
    @discardableResult private func save()->Bool{
        do{
            let data=try JSONEncoder().encode(jobs)
            let u=base.appendingPathComponent("queue.json")
            try LocalSafety.durableWrite(data,to:u);persistenceWrites+=1;return true
        }catch{self.error="No se pudo guardar la cola. "+error.localizedDescription;return false}
    }
    private func update(_ id:UUID,_ mutate:(inout LocalJob)->Void){if let i=jobs.firstIndex(where:{$0.id==id}){mutate(&jobs[i])}}
    func enqueue(_ inputs:[String],options:LocalOptions)->Bool{
        let urls=inputs.compactMap(LocalSafety.validURL)
        guard !urls.isEmpty,urls.count==inputs.count else{error="Introduce enlaces directos HTTP/HTTPS válidos.";return false}
        let sum=options.checksum.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard sum.isEmpty || (sum.count==options.checksumType.length && sum.allSatisfy{$0.isHexDigit}) else{error="La suma de verificación no es válida.";return false}
        guard urls.count==1 || sum.isEmpty else{error="Para verificar cada archivo, crea las descargas individualmente.";return false}
        let permitted=["User-Agent","Referer","Cookie"]
        guard options.headers.allSatisfy({permitted.contains($0.key) && !$0.value.contains("\r") && !$0.value.contains("\n")}) else{error="Encabezado no válido.";return false}
        guard options.headers.isEmpty || urls.allSatisfy({LocalSafety.sameOrigin($0,urls.first)}) else{error="Los encabezados privados solo pueden usarse en enlaces del mismo origen.";return false}
        do{try FileManager.default.createDirectory(at:options.folder,withIntermediateDirectories:true)}catch{self.error=error.localizedDescription;return false}
        for u in urls{
            let id=UUID(), future=(options.scheduled ?? .distantPast)>Date()
            let defaultName=LocalSafety.safeName(u.lastPathComponent)
            let custom=urls.count==1 && !options.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
            var j=LocalJob(id:id,source:u.absoluteString,name:custom ? LocalSafety.safeName(options.name):defaultName,folder:options.folder.path,status:future ? .scheduled:.waiting)
            j.connections=max(1,min(32,options.connections));j.limitKB=max(0,options.limitKB);j.checksumType=options.checksumType;j.checksum=sum;j.scheduled=options.scheduled;j.requiresHeaders = !options.headers.isEmpty
            headers[id]=options.headers;jobs.insert(j,at:0)
        }
        error=nil;save();pump();return true
    }
    func pause(_ id:UUID){guard let j=jobs.first(where:{$0.id==id}),!j.status.finished,j.status != .verifying else{return};update(id){$0.status = .paused;$0.rate=0;$0.activeConnections=0};workers[id]?.cancel();save()}
    func resume(_ id:UUID){
        guard let j=jobs.first(where:{$0.id==id}),!([.complete,.cancelled,.verifying,.active].contains(j.status)) else{return}
        if j.requiresHeaders && headers[id]==nil && !FileManager.default.fileExists(atPath:Self.journalURL(folder(id)).path){update(id){$0.status = .error;$0.error="Los encabezados privados no se guardan tras cerrar la app. Crea una descarga nueva con ellos."};save();return}
        update(id){$0.status = .waiting;$0.error=nil;$0.scheduled=nil};save();pump()
    }
    func remove(_ id:UUID){
        guard jobs.first(where:{$0.id==id})?.status != .verifying else{return}
        if let j=jobs.first(where:{$0.id==id}),j.status == .complete || j.status == .cancelled{
            guard workers[id]==nil else{return}
            jobs.removeAll{$0.id==id};headers[id]=nil;LocalSafety.discard(folder(id));save();return
        }
        update(id){$0.status = .cancelled;$0.rate=0;$0.activeConnections=0}
        workers[id]?.cancel()
        if workers[id]==nil{LocalSafety.discard(folder(id));headers[id]=nil}
        save()
    }
    private func pump(){
        refreshPolicy()
        let waiting=jobs.reversed().filter{$0.status == .waiting && workers[$0.id]==nil && (policyReasons.isEmpty || hasFinalizationJournal($0.id))}
        var changed=false
        for j in waiting.prefix(max(0,maxConcurrent-workers.count)){
            changed=true
            let id=j.id
            if j.requiresHeaders && headers[id]==nil && !FileManager.default.fileExists(atPath:Self.journalURL(folder(id)).path){update(id){$0.status = .paused;$0.error="Vuelve a añadir el enlace con sus encabezados."};continue}
            update(id){$0.status = .active;$0.error=nil;$0.rate=0}
            speedSamples[id]=nil
            workers[id]=Task{[weak self] in await self?.execute(id)}
        }
        if changed{save()}
    }
    private func probe(_ url:URL,_ header:[String:String]) async throws ->DownloadProbe{
        let (policy,permit)=try checkPolicy()
        let delegate=SafeHTTP(url,headers:header,permit:permit),session=URLSession(configuration:LocalSafety.configuration(policy),delegate:delegate,delegateQueue:nil)
        defer{session.finishTasksAndInvalidate()}
        var result=DownloadProbe(size:0,validator:nil,validatorHeader:nil,acceptsRange:false,name:nil)
        do{
            let (_,response)=try await session.data(for:LocalSafety.request(url,headers:header,method:"HEAD"))
            if let h=response as? HTTPURLResponse,h.statusCode==200,h.url==url{
                result.name=response.suggestedFilename
                let encoding=h.value(forHTTPHeaderField:"Content-Encoding") ?? "identity"
                if encoding.lowercased()=="identity"{
                    result.size=max(0,response.expectedContentLength)
                    if let etag=h.value(forHTTPHeaderField:"ETag"),etag.hasPrefix("\""),etag.hasSuffix("\""),etag.count>=2{result.validator=etag;result.validatorHeader="ETag"}
                    result.acceptsRange=(h.value(forHTTPHeaderField:"Accept-Ranges")?.lowercased()=="bytes") && result.validator != nil && result.size>0
                }
            }
        }catch{try Task.checkCancellation()}
        return result
    }
    private func makeSegments(total:Int64,count:Int)->[Segment]{
        let n=max(1,min(count,Int(max(1,total/(1024*1024)))))
        let size=total/Int64(n)+(total % Int64(n)==0 ? 0:1)
        return (0..<n).compactMap{i in let start=Int64(i)*size;if start>=total{return nil};return Segment(index:i,start:start,end:min(total-1,start+size-1))}
    }
    private func report(_ id:UUID,_ generation:UUID,_ index:Int,_ bytes:Int64){
        guard generations[id]==generation,jobs.first(where:{$0.id==id})?.status == .active else{return}
        let prior=segmentProgress[id]?[index] ?? 0
        segmentProgress[id,default:[:]][index]=max(prior,bytes)
        publishProgress(id,now:Date())
    }
    private func publishProgress(_ id:UUID,now:Date){
        guard let progress=segmentProgress[id],
              now.timeIntervalSince(lastProgressPublish[id] ?? .distantPast)>=0.25,
              let job=jobs.first(where:{$0.id==id}),job.status == .active else{return}
        let sum=progress.values.reduce(0,+)
        var details=job.segments
        if let values=details{details=values.map{LocalSegmentDisplay(id:$0.id,total:$0.total,received:min($0.total,max($0.received,progress[$0.id] ?? 0)))}}
        let active=details.map{$0.filter{$0.received<$0.total}.count} ?? job.activeConnections
        guard sum != job.bytes || active != job.activeConnections || details?.map({$0.received}) != job.segments?.map({$0.received}) else{return}
        lastProgressPublish[id]=now;update(id){$0.bytes=sum;$0.segments=details;$0.activeConnections=active}
    }
    private func clearParts(_ id:UUID){
        LocalSafety.discard(folder(id));try? FileManager.default.createDirectory(at:folder(id),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        segmentProgress[id]=[:];lastProgressPublish[id]=nil
        update(id){$0.bytes=0;$0.partCount=0;$0.validator=nil;$0.validatorHeader=nil;$0.segments=nil}
    }
    private func perform(_ job:LocalJob,_ meta:DownloadProbe,_ url:URL,_ hdr:[String:String],_ segmented:Bool) async throws ->[URL]{
        _ = try checkPolicy();let id=job.id,generation=UUID();generations[id]=generation
        if segmented{
            let segments=makeSegments(total:meta.size,count:job.connections)
            if job.validator != meta.validator || job.validatorHeader != meta.validatorHeader || job.total != meta.size || job.partCount != segments.count{clearParts(id)}
            update(id){$0.total=meta.size;$0.validator=meta.validator;$0.validatorHeader=meta.validatorHeader;$0.partCount=segments.count;$0.activeConnections=0}
            var initial:[Int:Int64]=[:]
            for s in segments{initial[s.index]=try LocalSafety.durableOffset(part(id,s.index),maximum:s.length)}
            segmentProgress[id]=initial;update(id){$0.bytes=initial.values.reduce(0,+);$0.segments=segments.map{LocalSegmentDisplay(id:$0.index,total:$0.length,received:initial[$0.index] ?? 0)};$0.activeConnections=segments.filter{(initial[$0.index] ?? 0)<$0.length}.count};save()
            let configuration=segments.map{($0,part(id,$0.index),initial[$0.index] ?? 0)}
            let perRate:Int64=job.limitKB>0 ? max(1,Int64(job.limitKB)*1024/Int64(segments.count)):0
            try await withThrowingTaskGroup(of:Void.self){group in
                for (s,p,initialBytes) in configuration where initialBytes<s.length{
                    group.addTask{[weak self] in
                        guard let self else{throw CancellationError()};let (requestPolicy,permit)=try await self.checkPolicy()
                        var req=LocalSafety.request(url,headers:hdr)
                        req.setValue("bytes=\(s.start+initialBytes)-\(s.end)",forHTTPHeaderField:"Range")
                        req.setValue(meta.validator,forHTTPHeaderField:"If-Range")
                        let transfer=StreamTransfer(url:url,headers:hdr,target:p,segment:s,total:meta.size,validator:meta.validator,validatorHeader:meta.validatorHeader,initial:initialBytes,rateLimit:perRate,networkPolicy:requestPolicy,permit:permit){bytes in
                            Task{@MainActor in self.report(id,generation,s.index,bytes)}
                        }
                        _=try await transfer.start(req)
                    }
                }
                do{while try await group.next() != nil{}}catch{group.cancelAll();throw error}
            }
            for s in segments where LocalSafety.bytes(part(id,s.index)) != s.length{throw TransferFailure(message:"Un segmento no coincide con el tamaño esperado.")}
            return segments.map{part(id,$0.index)}
        }
        clearParts(id)
        update(id){$0.total=meta.size;$0.activeConnections=1;$0.partCount=0}
        let target=part(id,0)
        let (policy,permit)=try checkPolicy()
        let transfer=StreamTransfer(url:url,headers:hdr,target:target,segment:nil,total:0,validator:nil,validatorHeader:nil,initial:0,rateLimit:Int64(job.limitKB)*1024,networkPolicy:policy,permit:permit){[weak self] bytes in
            Task{@MainActor in self?.report(id,generation,0,bytes)}
        }
        let suggested=try await transfer.start(LocalSafety.request(url,headers:hdr))
        if job.name=="descarga",let suggested{update(id){$0.name=LocalSafety.safeName(suggested)}}
        return [target]
    }
    private func execute(_ id:UUID) async{
        defer{
            if jobs.first(where:{$0.id==id})?.status == .cancelled{LocalSafety.discard(folder(id));headers[id]=nil}
            workers[id]=nil;segmentProgress[id]=nil;generations[id]=nil;speedSamples[id]=nil;lastProgressPublish[id]=nil
            update(id){$0.rate=0;$0.activeConnections=0};save();pump()
        }
        guard let job=jobs.first(where:{$0.id==id}),job.status == .active,!Task.isCancelled,let url=LocalSafety.validURL(job.source) else{return}
        do{
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at:folder(id),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let journalDir=folder(id)
            if FileManager.default.fileExists(atPath:Self.journalURL(journalDir).path){
                update(id){$0.status = .verifying};save()
                if let recovered=try await Task.detached(priority:.utility,operation:{try Self.recoverFinalization(job:job,journalDirectory:journalDir)}).value{
                    commitCompleted(id,recovered.0,recovered.1);return
                }
                update(id){$0.status = .active};save()
            }
            try Task.checkCancellation()
            if job.requiresHeaders && headers[id]==nil{update(id){$0.status = .paused;$0.error="Vuelve a añadir el enlace con sus encabezados."};return}
            let hdr=headers[id] ?? [:],meta=try await probe(url,hdr)
            try Task.checkCancellation()
            if job.name=="descarga" || job.name==LocalSafety.safeName(url.lastPathComponent),let name=meta.name,!name.isEmpty{update(id){$0.name=LocalSafety.safeName(name)}}
            let current=jobs.first(where:{$0.id==id}) ?? job
            if meta.size>0{
                let free=(try? base.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init) ?? Int64.max
                guard meta.size<Int64.max-16*1024*1024,free>meta.size+16*1024*1024 else{throw TransferFailure(message:"No hay espacio suficiente para descargar este archivo. Elige otra carpeta o libera espacio.")}
            }
            let paths:[URL]
            if meta.acceptsRange && current.connections>1 && meta.size>=2*1024*1024{
                do{paths=try await perform(current,meta,url,hdr,true)}
                catch is SegmentRejected{try Task.checkCancellation();paths=try await perform(current,meta,url,hdr,false)}
                catch let e as URLError where e.code == .cannotDecodeRawData || e.code == .cannotDecodeContentData {try Task.checkCancellation();paths=try await perform(current,meta,url,hdr,false)}
            }else{paths=try await perform(current,meta,url,hdr,false)}
            try Task.checkCancellation()
            update(id){$0.status = .verifying;$0.rate=0;$0.activeConnections=0;$0.bytes=paths.reduce(0){$0+LocalSafety.bytes($1)};if $0.total==0{$0.total=$0.bytes}}
            save()
            let finalJob=jobs.first(where:{$0.id==id}) ?? job
            let (output,digest)=try await Task.detached(priority:.utility){try Self.finishFile(paths,job:finalJob)}.value
            commitCompleted(id,output,digest)
        }catch{
            if jobs.first(where:{$0.id==id})?.status == .active || jobs.first(where:{$0.id==id})?.status == .verifying{
                update(id){$0.status = .error;$0.error=error is CancellationError ? "Descarga interrumpida. Pulsa Reintentar.":error.localizedDescription}
            }
        }
    }
    private func commitCompleted(_ id:UUID,_ output:URL,_ digest:String){
        update(id){$0.status = .complete;$0.resultPath=output.path;$0.name=output.lastPathComponent;$0.checksumActual=digest;$0.bytes=LocalSafety.bytes(output);$0.total=$0.bytes;$0.error=nil;if let parts=$0.segments{$0.segments=parts.map{LocalSegmentDisplay(id:$0.id,total:$0.total,received:$0.total)}}}
        // Never discard the durable journal before the completed queue state is persisted.
        if save(){LocalSafety.discard(folder(id));headers[id]=nil}
        if notifications{notify(output.lastPathComponent)}
    }
    nonisolated static func journalURL(_ dir:URL)->URL{dir.appendingPathComponent("finalization.json")}
    nonisolated static func hashFiles(_ paths:[URL],algorithm:LocalChecksum,writer:FileHandle?=nil)throws->(Int64,String){
        var sha=SHA256(),sha1=Insecure.SHA1(),md5=Insecure.MD5(),total:Int64=0
        for p in paths{
            let reader=try FileHandle(forReadingFrom:p);defer{try? reader.close()}
            while let data=try reader.read(upToCount:512*1024),!data.isEmpty{
                guard total<=Int64.max-Int64(data.count) else{throw TransferFailure(message:"Tamaño fuera de límite.")}
                total+=Int64(data.count);try writer?.write(contentsOf:data)
                switch algorithm{case .sha256:sha.update(data:data);case .sha1:sha1.update(data:data);case .md5:md5.update(data:data)}
            }
        }
        let digest:String
        switch algorithm{case .sha256:digest=sha.finalize().map{String(format:"%02x",$0)}.joined();case .sha1:digest=sha1.finalize().map{String(format:"%02x",$0)}.joined();case .md5:digest=md5.finalize().map{String(format:"%02x",$0)}.joined()}
        return(total,digest)
    }
    nonisolated static func promotePrepared(_ record:inout FinalizationRecord,job:LocalJob,journalDirectory:URL,afterJournal:(()->Void)?=nil,afterPromotion:(()->Void)?=nil)throws->(URL,String){
        let dest=URL(fileURLWithPath:job.folder,isDirectory:true).standardizedFileURL, staged=URL(fileURLWithPath:record.stagingPath).standardizedFileURL
        guard let sum=record.digest else{throw TransferFailure(message:"El archivo aún no está listo.")}
        var result=record.targetPath.map{URL(fileURLWithPath:$0).standardizedFileURL} ?? LocalSafety.uniqueURL(dest,job.name)
        for _ in 0..<4{
            guard FinalizationIdentity(result.deletingLastPathComponent(),directory:true)==record.destinationIdentity,FinalizationIdentity(dest,directory:true)==record.destinationIdentity,
                  FinalizationIdentity(staged)==record.stagingIdentity else{throw TransferFailure(message:"El temporal o destino cambió. Se conserva el diario.")}
            record.targetPath=result.path
            try LocalSafety.durableWrite(JSONEncoder().encode(record),to:journalURL(journalDirectory));afterJournal?()
            guard FinalizationIdentity(staged)==record.stagingIdentity,FinalizationIdentity(dest,directory:true)==record.destinationIdentity else{throw TransferFailure(message:"El temporal o destino cambió.")}
            if renameatx_np(AT_FDCWD,staged.path,AT_FDCWD,result.path,UInt32(RENAME_EXCL))==0{
                try LocalSafety.syncDirectory(dest)
                if staged.deletingLastPathComponent().path != dest.path{try LocalSafety.syncDirectory(staged.deletingLastPathComponent())}
                afterPromotion?();return(result,sum)
            }
            if errno==EEXIST{result=LocalSafety.uniqueURL(dest,job.name)}else{throw TransferFailure(message:"No se pudo promocionar el archivo sin sobrescribir.")}
        }
        throw TransferFailure(message:"No se pudo elegir un nombre libre.")
    }
    nonisolated static func recoverFinalization(job:LocalJob,journalDirectory:URL)throws->(URL,String)?{
        let marker=journalURL(journalDirectory)
        guard FileManager.default.fileExists(atPath:marker.path) else{return nil}
        var record=try JSONDecoder().decode(FinalizationRecord.self,from:Data(contentsOf:marker))
        let dest=URL(fileURLWithPath:job.folder,isDirectory:true).standardizedFileURL
        guard record.version==2,record.jobID==job.id,record.bytes>=0 else{throw TransferFailure(message:"Diario de finalización no válido; conserva los archivos para revisión.")}
        func checkDestination()throws{guard FinalizationIdentity(dest,directory:true)==record.destinationIdentity else{throw TransferFailure(message:"El destino no está disponible o ha cambiado. Reconéctalo sin eliminar el diario.")}}
        try checkDestination()
        let staged=URL(fileURLWithPath:record.stagingPath).standardizedFileURL
        let parentID=FinalizationIdentity(staged.deletingLastPathComponent(),directory:true),journalID=FinalizationIdentity(journalDirectory,directory:true)
        let validStagingPath=parentID != nil && (record.copied ? (parentID==record.destinationIdentity && staged.lastPathComponent.hasPrefix(".pablo-download-"+job.id.uuidString+"-")) : (parentID==journalID && staged.lastPathComponent.hasPrefix("part-")))
        guard validStagingPath else{throw TransferFailure(message:"Temporal de recuperación no válido. Se conserva el diario.")}
        if let target=record.targetPath,let sum=record.digest{
            let output=URL(fileURLWithPath:target).standardizedFileURL
            guard FinalizationIdentity(output.deletingLastPathComponent(),directory:true)==record.destinationIdentity else{throw TransferFailure(message:"Destino de recuperación no válido.")}
            if try FinalizationIdentity.inspect(output)==record.stagingIdentity{
                let (size,digest)=try hashFiles([output],algorithm:job.checksumType)
                guard size==record.bytes,digest==sum,(job.checksum.isEmpty || job.checksum.lowercased()==digest.lowercased()) else{throw TransferFailure(message:"El archivo ya guardado cambió. Se conserva sin modificar.")}
                try checkDestination();try LocalSafety.syncDirectory(dest)
                if staged.deletingLastPathComponent().path != dest.path {try LocalSafety.syncDirectory(staged.deletingLastPathComponent())}
                return(output,digest)
            }
            // Ready-before-rename is local work even if the network is unavailable.
            guard try FinalizationIdentity.inspect(staged)==record.stagingIdentity else{throw TransferFailure(message:"No se encuentra el temporal verificado ni el archivo final. Se conserva el diario.")}
            let (size,digest)=try hashFiles([staged],algorithm:job.checksumType)
            guard size==record.bytes,digest==sum,(job.checksum.isEmpty || job.checksum.lowercased()==digest.lowercased()) else{throw TransferFailure(message:"El temporal verificado cambió. Se conserva sin modificar.")}
            try checkDestination()
            return try promotePrepared(&record,job:job,journalDirectory:journalDirectory)
        }
        // Incomplete copy we created may be discarded, not an unrecognized file or original segment.
        try checkDestination()
        if record.copied,try FinalizationIdentity.inspect(staged)==record.stagingIdentity{
            try checkDestination();guard unlink(staged.path)==0 else{throw TransferFailure(message:"No se pudo limpiar el temporal propio.")}
            try LocalSafety.syncDirectory(dest)
        }
        try checkDestination();try LocalSafety.syncDirectory(dest)
        try FileManager.default.removeItem(at:marker);try LocalSafety.syncDirectory(journalDirectory)
        return nil
    }
    nonisolated static func finishFile(_ paths:[URL],job:LocalJob,afterStage:(()->Void)?=nil,afterJournal:(()->Void)?=nil,afterPromotion:(()->Void)?=nil)throws->(URL,String){
        let fm=FileManager.default
        guard let first=paths.first else{throw TransferFailure(message:"No hay archivo para verificar.")}
        let journalDir=first.deletingLastPathComponent(),marker=journalURL(journalDir)
        if let recovered=try recoverFinalization(job:job,journalDirectory:journalDir){return recovered}
        let dest=URL(fileURLWithPath:job.folder,isDirectory:true).standardizedFileURL
        try fm.createDirectory(at:dest,withIntermediateDirectories:true)
        guard let destIdentity=FinalizationIdentity(dest,directory:true) else{throw TransferFailure(message:"No se pudo verificar el destino.")}
        try LocalSafety.syncDirectory(dest)
        let bytes=try paths.reduce(Int64(0)){sum,p in let n=LocalSafety.bytes(p);guard n>=0,sum<=Int64.max-n else{throw TransferFailure(message:"Tamaño fuera de límite.")};return sum+n}
        let sourceID=journalDir.resourceValuesIfAvailableVolumeID,destID=dest.resourceValuesIfAvailableVolumeID
        let needsCopy=paths.count>1 || sourceID==nil || destID==nil || sourceID != destID
        let staging=needsCopy ? dest.appendingPathComponent(".pablo-download-"+job.id.uuidString+"-"+UUID().uuidString+".part"):first
        var writer:FileHandle?
        if needsCopy{
            let free=(try? dest.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init) ?? Int64.max
            guard bytes<Int64.max-16*1024*1024,free>bytes+16*1024*1024 else{throw TransferFailure(message:"El destino no tiene espacio para ensamblar los segmentos.")}
            let fd=open(staging.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard fd>=0 else{throw TransferFailure(message:"No se pudo crear el archivo temporal de destino.")}
            writer=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        }
        guard let identity=FinalizationIdentity(staging) else{try? writer?.close();throw TransferFailure(message:"No se pudo verificar el archivo temporal.")}
        var promoted=false
        defer{
            try? writer?.close()
            if !promoted,needsCopy,FinalizationIdentity(staging)==identity{_ = unlink(staging.path)}
        }
        var record=FinalizationRecord(version:2,jobID:job.id,stagingPath:staging.path,stagingIdentity:identity,copied:needsCopy,destinationIdentity:destIdentity,bytes:bytes,targetPath:nil,digest:nil)
        try LocalSafety.durableWrite(JSONEncoder().encode(record),to:marker);afterStage?()
        let (size,digest)=try hashFiles(paths,algorithm:job.checksumType,writer:writer)
        try writer?.synchronize();try writer?.close();writer=nil
        if !needsCopy{let input=try FileHandle(forWritingTo:staging);defer{try? input.close()};try input.synchronize()}
        guard size==bytes,(job.checksum.isEmpty || digest.lowercased()==job.checksum.lowercased()) else{throw TransferFailure(message:"El tamaño o checksum no coincide. No se guardó un archivo incorrecto.")}
        record.digest=digest;record.targetPath=LocalSafety.uniqueURL(dest,job.name).path
        // Preserve the verified stage for local recovery if promotion fails.
        try LocalSafety.durableWrite(JSONEncoder().encode(record),to:marker)
        promoted=true
        return try promotePrepared(&record,job:job,journalDirectory:journalDir,afterJournal:afterJournal,afterPromotion:afterPromotion)
    }
    private func notify(_ name:String){
        let center=UNUserNotificationCenter.current()
        center.getNotificationSettings{settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else{return}
            let content=UNMutableNotificationContent();content.title="Descarga completada";content.body=name
            center.add(UNNotificationRequest(identifier:UUID().uuidString,content:content,trigger:nil))
        }
    }
    func enableNotifications(){UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]){_,_ in}}
}
private extension URL{
    var resourceValuesIfAvailableVolumeID:String?{
        (try? resourceValues(forKeys:[.volumeIdentifierKey]).volumeIdentifier).map{String(describing:$0)}
    }
}
