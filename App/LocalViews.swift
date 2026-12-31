import SwiftUI
import UniformTypeIdentifiers
import QuickLook
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct GeneralDownloadsScreen:View{
    @ObservedObject var local:LocalDownloadManager
    @ObservedObject var remote:DownloadModel
    @State private var input=""
    @State private var filter="Todas"
    @State private var ending:LocalJob?
    @State private var search=""
    var localItems:[LocalJob]{local.jobs.filter { j in
        (filter=="Todas" || (filter=="Activas" && !j.status.finished) || (filter=="Historial" && j.status.finished)) &&
        (search.isEmpty || j.name.localizedCaseInsensitiveContains(search))
    }}
    var body:some View{
        ScrollView{
            VStack(alignment:.leading,spacing:18){
                HStack{
                    VStack(alignment:.leading,spacing:4){
                        Text("Descargas").font(.largeTitle.bold())
                        Text("Todo lo que descargas, en un solo sitio.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Label(local.networkOK ? "En línea":"Sin red",systemImage:local.networkOK ? "wifi":"wifi.slash")
                        .foregroundStyle(local.networkOK ? .green:.orange).font(.caption.weight(.semibold))
                }
                VStack(alignment:.leading,spacing:15){
                    HStack{
                        Image(systemName:"arrow.down.circle.fill").font(.system(size:36))
                        VStack(alignment:.leading){Text("Tu gestor de descargas").font(.headline);Text("Archivos locales").font(.caption).opacity(0.85)}
                        Spacer()
                    }
                    HStack{Text(fileSize(local.totalSpeed)+"/s").font(.system(.largeTitle,design:.rounded,weight:.bold)).contentTransition(.numericText()).minimumScaleFactor(0.5).lineLimit(1);Spacer();Text("VELOCIDAD TOTAL").font(.caption2.weight(.semibold))}
                    HStack{Label("\(local.activeCount) en cola",systemImage:"tray.full");Spacer();Text(fileSize(localFree)+" libres en disco")}
                        .font(.subheadline)
                }.padding(20).foregroundStyle(.white)
                    .background(LinearGradient(colors:[Color(red:0.06,green:0.16,blue:0.37),accent],startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:26))
                HStack(spacing:10){
                    Tile(label:"Este dispositivo",value:"\(local.jobs.count)",icon:"laptopcomputer",color:accent)
                    Tile(label:"Completadas",value:"\(local.jobs.filter{$0.status == .complete}.count)",icon:"checkmark.circle.fill",color:.green)
                }
                HStack{
                    TextField("Pega uno o varios enlaces HTTP(S)",text:$input,axis:.vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
                    Button{remote.pendingURL=input;input=""}label:{Label("Añadir",systemImage:"plus")}.pabloPrimaryButton().disabled(input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
                Picker("Estado",selection:$filter){ForEach(["Todas","Activas","Historial"],id:\.self){Text($0)}}.pickerStyle(.segmented)
                TextField("Buscar descarga",text:$search).textFieldStyle(.roundedBorder)
                    if !localItems.isEmpty{
                        HStack{Label("Este dispositivo",systemImage:"laptopcomputer").font(.headline);Spacer();Button("Pausar todo"){for j in local.jobs where j.status == .active || j.status == .waiting || j.status == .waitingPolicy || j.status == .waitingNetwork{local.pause(j.id)}}.pabloSecondaryButton()}
                        ForEach(localItems){j in LocalDownloadCard(job:j,waitReasons:local.policyReasons.map(\.title),pause:{local.pause(j.id)},resume:{local.resume(j.id)},remove:{ending=j})}
                    }
                if localItems.isEmpty{
                    VStack(spacing:12){Image(systemName:"arrow.down.to.line.circle").font(.system(size:48)).foregroundStyle(.secondary);Text("No hay descargas").font(.headline);Text("Pega un enlace o captura un archivo desde el navegador integrado.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)}
                        .frame(maxWidth:.infinity).padding(35)
                }
                if let error=local.error{Text(error).foregroundStyle(.red).font(.caption)}
            }.frame(maxWidth:900).padding(20)
        }.navigationTitle("Descargas")
            .confirmationDialog(ending?.status == .complete ? "Quitar del historial":"Cancelar descarga",isPresented:Binding(get:{ending != nil},set:{if !$0{ending=nil}}),titleVisibility:.visible){
                Button(ending?.status == .complete ? "Quitar del historial":"Cancelar descarga",role:.destructive){if let j=ending{local.remove(j.id)};ending=nil}
                Button("Volver",role:.cancel){ending=nil}
            }message:{Text("El archivo completado se conserva.")}

    }
    private var localFree:Int64{(try? local.defaultFolder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init) ?? 0}
}
struct LocalDownloadCard:View{
    let job:LocalJob
    let waitReasons:[String]
    let pause:()->Void
    let resume:()->Void
    let remove:()->Void
    @State private var preview:URL?
    @State private var archiveError:String?
    @State private var archiveTask:Task<Void,Never>?
    @State private var archiveResult:URL?
    @State private var copyingLink=false
    var color:Color{
        switch job.status{case .complete:return .green;case .error:return .red;case .paused,.waiting,.scheduled,.waitingNetwork,.waitingPolicy:return .orange;case .cancelled:return .secondary;case .active,.verifying:return accent}
    }
    var body:some View{
        VStack(alignment:.leading,spacing:11){
            HStack(alignment:.top){
                Image(systemName:job.status == .complete ? "checkmark.circle.fill":"doc.fill").font(.title2).foregroundStyle(color).frame(width:36)
                VStack(alignment:.leading,spacing:4){Text(job.name).font(.headline).lineLimit(2);Text(job.label).font(.caption.weight(.semibold)).foregroundStyle(color)}
                Spacer()
                if job.status == .active || job.status == .waiting || job.status == .scheduled || job.status == .waitingNetwork || job.status == .waitingPolicy{
                    Button(action:pause){Image(systemName:"pause.fill")}.pabloSecondaryButton().accessibilityLabel("Pausar")
                }
                if job.status == .paused || job.status == .error{
                    Button(action:resume){Image(systemName:job.status == .error ? "arrow.clockwise":"play.fill")}.pabloPrimaryButton().accessibilityLabel(job.status == .error ? "Reintentar":"Reanudar")
                }
                Menu{
                    Button("Copiar enlace…"){copyingLink=true}
                    if let file=job.result{
                        Button("Vista rápida"){preview=file}
                        #if os(macOS)
                        Button("Mostrar en Finder"){NSWorkspace.shared.activateFileViewerSelecting([file])}
                        Button("Abrir archivo"){NSWorkspace.shared.open(file)}
                        if ArchiveExtractor.supports(file){Button("Extraer a…"){extract(file)}.disabled(archiveTask != nil)}
                        #endif
                        ShareLink(item:file){Label("Compartir",systemImage:"square.and.arrow.up")}
                    }
                    if job.status != .verifying{
                        Button(job.status.finished ? "Quitar del historial":"Cancelar",role:.destructive,action:remove)
                    }
                }label:{Image(systemName:"ellipsis.circle").font(.title3)}
            }
            if job.total>0{ProgressView(value:job.progress).tint(color)}
            else if job.status == .active || job.status == .verifying{ProgressView().progressViewStyle(.linear)}
            HStack{
                Text(fileSize(job.bytes)+(job.total>0 ? " / "+fileSize(job.total):""))
                Spacer()
                if job.rate>0{Text(fileSize(job.rate)+"/s");if job.total>job.bytes{Text(eta)}}
                if job.total>0{Text("\(Int(job.progress*100))%")}
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack{
                Label("Local",systemImage:"laptopcomputer")
                if job.activeConnections>0{Label("\(job.activeConnections) conexiones",systemImage:"network")}
                if job.status == .scheduled,let date=job.scheduled{Text(date.formatted(date:.abbreviated,time:.shortened))}
                if job.status == .complete,job.checksumActual != nil{Label(job.checksum.isEmpty ? "Huella calculada":"Checksum verificado",systemImage:"checkmark.shield")}
                Spacer()
            }.font(.caption2).foregroundStyle(.secondary)
            if job.status == .waitingPolicy || job.status == .waitingNetwork {Text(waitReasons.isEmpty ? "Esperando condiciones de descarga":waitReasons.joined(separator:" · ")).font(.caption).foregroundStyle(.orange)}
            if let segments=job.segments,!segments.isEmpty{
                DisclosureGroup("Progreso por segmentos (\(segments.count))"){
                    ForEach(segments){part in
                        HStack{
                            Text("Segmento \(part.id+1)").font(.caption)
                            ProgressView(value:part.total>0 ? min(1,max(0,Double(part.received)/Double(part.total))):0)
                            Text(fileSize(part.received)+" / "+fileSize(part.total)).font(.caption.monospacedDigit())
                        }
                    }
                }
            }
            if archiveTask != nil{HStack{ProgressView().controlSize(.small);Text("Extrayendo…");Spacer();Button("Cancelar extracción"){archiveTask?.cancel()}}}
            if let result=archiveResult{Label("Extraído: "+result.lastPathComponent,systemImage:"checkmark.circle").font(.caption)}
            if let archiveError{Text(archiveError).foregroundStyle(.red).font(.caption)}
            if let error=job.error{Text(error).font(.caption).foregroundStyle(.red)}
            if let actual=job.checksumActual{
                DisclosureGroup(job.checksumType.rawValue){Text(actual).font(.caption.monospaced()).textSelection(.enabled)}
            }
        }.padding(17).background(.thinMaterial,in:RoundedRectangle(cornerRadius:20))
            .quickLookPreview($preview)
            .onDisappear{archiveTask?.cancel()}
            .confirmationDialog("Copiar enlace al portapapeles",isPresented:$copyingLink,titleVisibility:.visible){
                Button("Copiar"){ 
                    #if os(macOS)
                    NSPasteboard.general.clearContents();NSPasteboard.general.setString(job.source,forType:.string)
                    #else
                    UIPasteboard.general.string=job.source
                    #endif
                }
                Button("Cancelar",role:.cancel){}
            }message:{Text("El enlace podría incluir una firma privada. Compártelo solo con quien corresponda.")}
    }
    #if os(macOS)
    private func extract(_ source:URL){
        let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false
        guard panel.runModal() == .OK,let destination=panel.url else{return}
        archiveError=nil;archiveResult=nil
        archiveTask=Task{
            let worker=Task.detached(priority:.utility){try ArchiveExtractor.extract(source,to:destination)}
            defer{archiveTask=nil}
            do{archiveResult=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})}
            catch{archiveError=error.localizedDescription}
        }
    }
    #endif
    private var eta:String{
        guard job.rate>0,job.total>job.bytes else{return "—"}
        let f=DateComponentsFormatter();f.allowedUnits=[.hour,.minute,.second];f.unitsStyle = .abbreviated
        return f.string(from:Double(job.total-job.bytes)/Double(job.rate)) ?? "—"
    }
}

struct GeneralDownloadSheet:View{
    @ObservedObject var remote:DownloadModel
    @ObservedObject var local:LocalDownloadManager
    @State private var input=""
    @State private var folder:URL?
    @State private var connections=8
    @State private var sum=""
    @State private var algorithm:LocalChecksum = .sha256
    @State private var name=""
    @State private var speedLimit=0
    @State private var scheduled=false
    @State private var when=Date().addingTimeInterval(60)
    @State private var advanced=false
    @State private var profile="Normal"
    var lines:[String]{input.split(whereSeparator:\.isNewline).map{String($0).trimmingCharacters(in:.whitespacesAndNewlines)}.filter{!$0.isEmpty}}
    var body:some View{
        NavigationStack{
            Form{
                Section("Enlaces"){
                    TextField("Uno o varios enlaces HTTP/HTTPS",text:$input,axis:.vertical).lineLimit(2...5).textFieldStyle(.roundedBorder)
                    Text("Cada línea crea una descarga independiente. Usa solo enlaces de archivos que puedas descargar legalmente.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Guardar en"){
                        Label((folder ?? local.defaultFolder).lastPathComponent,systemImage:"folder.fill")
                        Text((folder ?? local.defaultFolder).path).font(.caption).foregroundStyle(.secondary)
                        #if os(macOS)
                        Button("Elegir otra carpeta / USB local…"){let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.allowsMultipleSelection=false;panel.directoryURL=folder ?? local.defaultFolder;if panel.runModal() == .OK{folder=panel.url}}
                        #endif
                }
                Section("Rendimiento"){
                        Picker("Perfil",selection:$profile){Text("Ahorro").tag("Ahorro");Text("Normal").tag("Normal");Text("Turbo").tag("Turbo");Text("Personal").tag("Personal")}
                        Stepper("Conexiones por archivo: \(connections)",value:$connections,in:1...32)
                        Stepper(speedLimit==0 ? "Velocidad: sin límite":"Límite: \(speedLimit) KB/s",value:$speedLimit,in:0...100000,step:128)
                        Text("Se usan conexiones paralelas solo si el servidor permite rangos verificables.").font(.caption).foregroundStyle(.secondary)
                        Toggle("Programar descarga",isOn:$scheduled)
                        if scheduled{DatePicker("Iniciar",selection:$when,in:Date()...)}
                }
                Section("Opciones avanzadas"){
                    DisclosureGroup("Nombre y verificación",isExpanded:$advanced){
                        TextField("Nombre (opcional)",text:$name)
                                Picker("Checksum",selection:$algorithm){ForEach(LocalChecksum.allCases){Text($0.rawValue).tag($0)}}
                            TextField("Hash esperado (opcional)",text:$sum).textFieldStyle(.roundedBorder)

                    }
                }
                if let error=local.error{Text(error).font(.caption).foregroundStyle(.red)}
            }.formStyle(.grouped).navigationTitle("Nueva descarga")
                .toolbar{
                    ToolbarItem(placement:.cancellationAction){Button("Cancelar"){remote.pendingURL=nil}}
                    ToolbarItem(placement:.confirmationAction){Button("Descargar"){start()}.disabled(lines.isEmpty)}
                }
        }.frame(minWidth:350,minHeight:520)
            .onAppear{input=remote.pendingURL ?? "";folder=local.defaultFolder;connections=local.defaultConnections;speedLimit=local.defaultLimit;local.error=nil}
            .onChange(of:profile){_,value in
                switch value{case "Ahorro":connections=2;speedLimit=1024;case "Normal":connections=local.defaultConnections;speedLimit=local.defaultLimit;case "Turbo":connections=16;speedLimit=0;default:break}
            }
    }
    private func start(){
            var options=LocalOptions(folder:folder ?? local.defaultFolder)
            options.connections=connections;options.limitKB=speedLimit;options.checksumType=algorithm;options.checksum=sum;options.name=name;options.scheduled=scheduled ? when:nil
            if local.enqueue(lines,options:options){remote.pendingURL=nil}
    }
}

struct LocalFileEntry:Identifiable{
    let url:URL
    let isDir:Bool
    let size:Int64
    let modified:Date
    var id:URL{url}
    var name:String{url.lastPathComponent}
}
struct LocalFilesScreen:View{
    @ObservedObject var local:LocalDownloadManager
    @State private var root:URL?
    @State private var current:URL?
    @State private var entries:[LocalFileEntry]=[]
    @State private var search=""
    @State private var sort="Nombre"
    @State private var preview:URL?
    @State private var rename:LocalFileEntry?
    @State private var newName=""
    @State private var showRename=false
    @State private var showNewFolder=false
    @State private var trash:LocalFileEntry?
    @State private var failure:String?
    @State private var extractionTask:Task<Void,Never>?
    var shown:[LocalFileEntry]{
        let items=entries.filter{search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)}
        return items.sorted{
            if $0.isDir != $1.isDir{return $0.isDir}
            switch sort{case "Tamaño":return $0.size>$1.size;case "Fecha":return $0.modified>$1.modified;default:return $0.name.localizedStandardCompare($1.name) == .orderedAscending}
        }
    }
    var body:some View{
        VStack(spacing:0){
            HStack{
                VStack(alignment:.leading){Text("Archivos").font(.largeTitle.bold());Text(current?.path ?? local.defaultFolder.path).font(.caption).lineLimit(2).foregroundStyle(.secondary)}
                Spacer()
                Button{reload()}label:{Image(systemName:"arrow.clockwise")}
                #if os(macOS)
                Button{let p=NSOpenPanel();p.canChooseDirectories=true;p.canChooseFiles=false;if p.runModal() == .OK,let u=p.url{root=u;current=u;reload()}}label:{Image(systemName:"folder.badge.gearshape")}.help("Elegir carpeta")
                #endif
            }.padding()
            HStack{
                Button{if let current{self.current=current.deletingLastPathComponent();reload()}}label:{Image(systemName:"chevron.up")}.disabled(current==nil || current==root)
                TextField("Buscar archivos",text:$search).textFieldStyle(.roundedBorder)
                Menu{ForEach(["Nombre","Fecha","Tamaño"],id:\.self){s in Button(s){sort=s}}}label:{Label(sort,systemImage:"arrow.up.arrow.down")}
                Button{newName="";showNewFolder=true}label:{Image(systemName:"folder.badge.plus")}
            }.padding(.horizontal).padding(.bottom,10)
            if shown.isEmpty{Spacer();VStack{Image(systemName:"folder").font(.largeTitle).foregroundStyle(.secondary);Text("Sin archivos").font(.headline)};Spacer()}
            else{List(shown){entry in
                HStack{
                    Image(systemName:entry.isDir ? "folder.fill":"doc.fill").foregroundStyle(entry.isDir ? accent:.secondary)
                    Button{if entry.isDir{current=entry.url;reload()}else{preview=entry.url}}label:{
                        VStack(alignment:.leading){Text(entry.name);if !entry.isDir{Text(fileSize(entry.size)).font(.caption).foregroundStyle(.secondary)}}
                    }.buttonStyle(.plain)
                    Spacer()
                    Menu{
                        if !entry.isDir{
                            Button("Vista rápida"){preview=entry.url}
                            ShareLink(item:entry.url){Label("Compartir",systemImage:"square.and.arrow.up")}
                        }
                        Button("Renombrar"){rename=entry;newName=entry.name;showRename=true}
                        #if os(macOS)
                        Button("Mostrar en Finder"){NSWorkspace.shared.activateFileViewerSelecting([entry.url])}
                        if !entry.isDir{Button("Abrir en aplicación del sistema"){NSWorkspace.shared.open(entry.url)};if ArchiveExtractor.supports(entry.url){Button("Extraer a…"){extractFile(entry)}.disabled(extractionTask != nil)}}
                        Button("Copiar a…"){moveOrCopy(entry,false)}
                        Button("Mover a…"){moveOrCopy(entry,true)}
                        Button("Mover a Papelera",role:.destructive){trash=entry}
                        #endif
                    }label:{Image(systemName:"ellipsis.circle")}
                }.padding(.vertical,4)
            }.listStyle(.plain)}
            if extractionTask != nil{HStack{ProgressView().controlSize(.small);Text("Extrayendo…");Spacer();Button("Cancelar"){extractionTask?.cancel()}}.padding()}
            if let failure{Text(failure).font(.caption).foregroundStyle(.red).padding(8)}
        }.onAppear{root=local.defaultFolder;current=root;reload()}.onChange(of:local.jobs.filter{$0.status == .complete}.count){_,_ in reload()}
            .onDisappear{extractionTask?.cancel()}
            .quickLookPreview($preview)
            .alert("Renombrar",isPresented:$showRename){
                TextField("Nombre",text:$newName)
                Button("Guardar"){
                    guard let entry=rename else{return}
                    let safe=LocalSafety.safeName(newName)
                    let dest=entry.url.deletingLastPathComponent().appendingPathComponent(safe)
                    do{guard !FileManager.default.fileExists(atPath:dest.path) else{throw APIError(message:"Ya existe ese nombre.")};try FileManager.default.moveItem(at:entry.url,to:dest);reload()}catch{failure=error.localizedDescription}
                }
                Button("Cancelar",role:.cancel){}
            }
            .alert("Nueva carpeta",isPresented:$showNewFolder){
                TextField("Nombre",text:$newName)
                Button("Crear"){do{try FileManager.default.createDirectory(at:(current ?? local.defaultFolder).appendingPathComponent(LocalSafety.safeName(newName)),withIntermediateDirectories:false);reload()}catch{failure=error.localizedDescription}}
                Button("Cancelar",role:.cancel){}
            }
            #if os(macOS)
            .confirmationDialog("Mover \(trash?.name ?? "archivo") a la Papelera",isPresented:Binding(get:{trash != nil},set:{if !$0{trash=nil}}),titleVisibility:.visible){
                Button("Mover a Papelera",role:.destructive){if let entry=trash{do{try FileManager.default.trashItem(at:entry.url,resultingItemURL:nil);reload()}catch{failure=error.localizedDescription}};trash=nil}
                Button("Cancelar",role:.cancel){trash=nil}
            }
            #endif
    }
    private func reload(){
        do{
            let urls=try FileManager.default.contentsOfDirectory(at:current ?? local.defaultFolder,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey],options:[.skipsHiddenFiles])
            entries=urls.compactMap{u in
                guard let r=try? u.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey]),r.isSymbolicLink != true else{return nil}
                return LocalFileEntry(url:u,isDir:r.isDirectory ?? false,size:Int64(r.fileSize ?? 0),modified:r.contentModificationDate ?? .distantPast)
            };failure=nil
        }catch{failure=error.localizedDescription;entries=[]}
    }
    #if os(macOS)
    private func extractFile(_ entry:LocalFileEntry){
        let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false
        guard panel.runModal() == .OK,let destination=panel.url else{return}
        failure=nil
        extractionTask=Task{
            let worker=Task.detached(priority:.utility){try ArchiveExtractor.extract(entry.url,to:destination)}
            defer{extractionTask=nil}
            do{_ = try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()});reload()}
            catch{failure=error.localizedDescription}
        }
    }
    private func moveOrCopy(_ entry:LocalFileEntry,_ move:Bool){
        let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false
        guard panel.runModal() == .OK,let folder=panel.url else{return}
        let source=entry.url.standardizedFileURL, destination=folder.standardizedFileURL
        guard !entry.isDir || !(destination.path==source.path || destination.path.hasPrefix(source.path+"/")) else{failure="No puedes copiar una carpeta dentro de sí misma.";return}
        let target=LocalSafety.uniqueURL(destination,entry.name)
        Task{do{
            try await Task.detached(priority:.utility){if move{try FileManager.default.moveItem(at:source,to:target)}else{try FileManager.default.copyItem(at:source,to:target)}}.value
            reload()
        }catch{failure=error.localizedDescription}}
    }
    #endif
}
struct SettingsHub:View{
    @ObservedObject var local:LocalDownloadManager
    var body:some View{
        VStack(spacing:0){
                Form{
                    Section("Motor local"){
                        LabeledContent("Carpeta por defecto",value:local.defaultFolder.path)
                        Stepper("Descargas simultáneas: \(local.maxConcurrent)",value:$local.maxConcurrent,in:1...4)
                        Stepper("Conexiones predeterminadas: \(local.defaultConnections)",value:$local.defaultConnections,in:1...32)
                        Stepper(local.defaultLimit==0 ? "Velocidad predeterminada: sin límite":"Límite: \(local.defaultLimit) KB/s",value:$local.defaultLimit,in:0...100000,step:128)
                        Picker("Red permitida",selection:$local.networkPolicy){ForEach(DownloadNetworkPolicy.allCases){policy in Text(policy.title).tag(policy)}}
                        Toggle("Pausar con batería baja",isOn:$local.batteryPolicyEnabled)
                        if local.batteryPolicyEnabled{Stepper("Pausa al \(local.batteryThreshold)% · reanuda +5% o corriente",value:$local.batteryThreshold,in:5...50)}
                        Toggle("Pausar en modo de bajo consumo",isOn:$local.pauseLowPower)
                        if !local.policyReasons.isEmpty{Text(local.policyReasons.map(\.title).joined(separator:" · ")).foregroundStyle(.orange)}
                        Label(local.networkOK ? "Red disponible":"Esperando red",systemImage:local.networkOK ? "wifi":"wifi.slash")
                    }
                    Section("Avisos"){
                        Button("Permitir avisos de descargas completadas"){local.enableNotifications()}
                        Text("La cola se guarda localmente. El navegador no reenvía cookies ni credenciales automáticamente.").font(.caption).foregroundStyle(.secondary)
                    }
                }.formStyle(.grouped)
        }.navigationTitle("Ajustes")
    }
}
