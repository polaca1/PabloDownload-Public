import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

let accent=Color(red:0.16,green:0.51,blue:0.94)
// Native macOS/iOS 26+ Liquid Glass on the interactive controls, with
// a material fallback for older deployment targets.
extension View {
    @ViewBuilder func pabloGlassChrome(radius: CGFloat = 18, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: .rect(cornerRadius: radius))
        } else {
            self.background(.thinMaterial, in: RoundedRectangle(cornerRadius: radius))
        }
    }
    @ViewBuilder func pabloPrimaryButton() -> some View {
        if #available(macOS 26.0, iOS 26.0, *) { self.buttonStyle(.glassProminent) }
        else { self.buttonStyle(.borderedProminent) }
    }
    @ViewBuilder func pabloSecondaryButton() -> some View {
        if #available(macOS 26.0, iOS 26.0, *) { self.buttonStyle(.glass) }
        else { self.buttonStyle(.bordered) }
    }
}

@main struct PabloDownloadApp:App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(DownloadLifecycle.self) private var lifecycle
    #endif
    @StateObject private var model=DownloadModel()
    @StateObject private var local=LocalDownloadManager()
    @StateObject private var browser=BrowserStore()
    var body:some Scene {
        WindowGroup {
            RootView(model:model,browser:browser,local:local)
                .tint(accent)
                .sheet(isPresented:Binding(get:{model.pendingURL != nil},set:{if !$0{model.pendingURL=nil}})) {
                    GeneralDownloadSheet(remote:model,local:local)
                }
        }
        #if os(macOS)
        .defaultSize(width:1020,height:720)
        #endif
    }
}
enum AppSection:String,CaseIterable,Identifiable {
    case browser="Navegador", downloads="Descargas", files="Archivos", settings="Ajustes", help="Ayuda"
    #if os(macOS)
    case dashboard="Mi Mac"
    #endif
    var id:String{rawValue}
    var icon:String {
        switch self{case .browser:return "safari";case .downloads:return "arrow.down.circle.fill";case .files:return "folder";case .settings:return "gearshape";case .help:return "questionmark.circle"
        #if os(macOS)
        case .dashboard:return "gauge.with.dots.needle.67percent"
        #endif
        }
    }
}
struct RootView:View {
    @ObservedObject var model:DownloadModel
    @ObservedObject var browser:BrowserStore
    @ObservedObject var local:LocalDownloadManager
    @State private var section:AppSection? = .downloads
    @AppStorage("publicWelcomeSeen") private var welcomeSeen=false
    var body:some View {
        Group {
            #if os(macOS)
            NavigationSplitView {
                VStack(alignment:.leading,spacing:18) {
                    HStack(spacing:10){Image(systemName:"arrow.down.circle.fill").font(.system(size:36)).foregroundStyle(accent);VStack(alignment:.leading){Text("PabloDownload").font(.headline);Text("Edición pública · local").font(.caption).foregroundStyle(.secondary)}}
                        .padding(.horizontal,16).padding(.top,18)
                    List(AppSection.allCases,selection:$section){item in Label(item.rawValue,systemImage:item.icon).tag(item)}
                    Spacer(minLength:0);Label(local.networkOK ? "Local activo":"Sin red",systemImage:"arrow.down.circle").font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                }.navigationSplitViewColumnWidth(min:210,ideal:235)
            } detail:{destination(section ?? .downloads)}
            #else
            TabView(selection:$section) {
                ForEach(AppSection.allCases){item in
                    NavigationStack{destination(item)}.tabItem{Label(item.rawValue,systemImage:item.icon)}.tag(Optional(item))
                }
            }
            #endif
        }.sheet(isPresented:Binding(get:{!welcomeSeen},set:{if !$0{welcomeSeen=true}})){PublicWelcome(onDone:{welcomeSeen=true})}
        .onAppear {
            browser.captured={ model.pendingURL=$0.absoluteString }
            browser.unsupported={model.error=$0}
        }
        .alert("PabloDownload",isPresented:Binding(get:{model.error != nil},set:{if !$0{model.error=nil}})) {
            Button("Aceptar",role:.cancel){model.error=nil}
        } message:{Text(model.error ?? "")}
    }
    @ViewBuilder func destination(_ item:AppSection)->some View {
        switch item {
        case .browser:BrowserScreen(store:browser,model:model)
        case .downloads:GeneralDownloadsScreen(local:local,remote:model)
        case .files:LocalFilesScreen(local:local)
        case .settings:SettingsHub(local:local)
        case .help:PublicWelcome(onDone:nil)
        #if os(macOS)
        case .dashboard:SystemDashboardView()
        #endif
        }
    }
}
struct Tile:View {
    let label:String;let value:String;let icon:String;let color:Color
    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            Image(systemName:icon).font(.headline).foregroundStyle(color)
            Text(value).font(.system(.title3,design:.rounded,weight:.bold)).contentTransition(.numericText()).lineLimit(1).minimumScaleFactor(0.65)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading).padding(14).background(.thinMaterial,in:RoundedRectangle(cornerRadius:20))
    }
}
struct BrowserScreen:View {
    @ObservedObject var store:BrowserStore;@ObservedObject var model:DownloadModel
    @State private var showTabs=false
    @State private var showHistory=false
    var body:some View {
        VStack(spacing:0){
            if let tab=store.active {
                BrowserControls(tab:tab,store:store,model:model,showTabs:{showTabs=true},showHistory:{showHistory=true})
                Divider()
                BrowserCanvas(tab:tab,store:store).id(tab.id)
            }
        }.navigationTitle("Navegador")
        .sheet(isPresented:$showTabs){
            NavigationStack{List {
                ForEach(store.tabs){tab in HStack{Button {store.selected=tab.id;showTabs=false} label:{Label(tab.title,systemImage:store.selected==tab.id ? "checkmark.circle.fill":"safari")};Spacer();Button{store.close(tab.id)}label:{Image(systemName:"xmark.circle")}.buttonStyle(.plain)}}
                Button{store.add();showTabs=false}label:{Label("Nueva pestaña",systemImage:"plus")}
            }.navigationTitle("Pestañas").toolbar{Button("Cerrar"){showTabs=false}}}.frame(minWidth:320,minHeight:350)
        }
        .sheet(isPresented:$showHistory){
            NavigationStack{List{
                Section("Favoritos"){ForEach(store.favorites,id:\.self){url in Button(url){store.open(url);showHistory=false}.lineLimit(2)}}
                Section("Historial"){ForEach(store.history,id:\.self){url in Button(url){store.open(url);showHistory=false}.lineLimit(2)}}
            }.navigationTitle("Biblioteca").toolbar{Button("Cerrar"){showHistory=false}}}.frame(minWidth:320,minHeight:350)
        }
    }
}
struct BrowserCanvas:View {
    @ObservedObject var tab:WebTab;@ObservedObject var store:BrowserStore
    var body:some View {
        ZStack {
            WebContainer(tab:tab)
            if tab.web.url==nil && !tab.loading {
                VStack(spacing:12){Image(systemName:"safari").font(.system(size:64)).foregroundStyle(accent);Text("Explora y descarga").font(.title2.bold());Text("Busca una página o pega su enlace. Si detectamos un archivo, podrás descargarlo en este dispositivo.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal,28)
                    if let first=store.favorites.first {Button(first){store.open(first)}.lineLimit(1)}}
                    .frame(maxWidth:.infinity,maxHeight:.infinity).background(.background)
            }
        }
    }
}
struct BrowserControls:View {
    @ObservedObject var tab:WebTab;@ObservedObject var store:BrowserStore;@ObservedObject var model:DownloadModel
    let showTabs:()->Void;let showHistory:()->Void
    var body:some View {
        VStack(spacing:8) {
            HStack{Image(systemName:"magnifyingglass").foregroundStyle(.secondary);TextField("Buscar o introducir URL",text:$tab.address).onSubmit{store.open(tab.address)};Button {store.open(tab.address)} label:{Image(systemName:"arrow.right.circle.fill").font(.title2)}.buttonStyle(.plain).foregroundStyle(accent)}
                .padding(11).pabloGlassChrome(radius: 16, interactive: true)
            HStack(spacing:20){
                Button{tab.web.goBack()}label:{Image(systemName:"chevron.left")}.disabled(!tab.canBack)
                Button{tab.web.goForward()}label:{Image(systemName:"chevron.right")}.disabled(!tab.canForward)
                Button{if tab.loading{tab.web.stopLoading();tab.loading=false}else{tab.web.reload()}}label:{Image(systemName:tab.loading ? "xmark":"arrow.clockwise")}
                Spacer()
                Menu{
                    Button("Descargar esta dirección"){model.pendingURL=tab.web.url?.absoluteString ?? tab.address}
                    Button("Copiar dirección"){
                        #if os(iOS)
                        UIPasteboard.general.string=tab.web.url?.absoluteString ?? tab.address
                        #else
                        NSPasteboard.general.clearContents();NSPasteboard.general.setString(tab.web.url?.absoluteString ?? tab.address,forType:.string)
                        #endif
                    }
                    if let url=tab.web.url{Button(store.favorites.contains(url.absoluteString) ? "Quitar favorito":"Añadir a favoritos"){store.favorite(url)}}
                }label:{Image(systemName:"arrow.down.circle.fill").font(.title2)}
                Button(action:showHistory){Image(systemName:"book")}
                Button(action:showTabs){Image(systemName:"square.on.square")}
            }.pabloSecondaryButton().font(.title3)
        }.padding(12)
    }
}

struct PublicWelcome:View {
    let onDone:(()->Void)?
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:22){
                Image(systemName:"arrow.down.circle.fill").font(.system(size:54)).foregroundStyle(accent).accessibilityHidden(true)
                Text("Bienvenido a PabloDownload Public").font(.largeTitle.bold())
                Text("Gestiona descargas de archivos en tu dispositivo, sin cuentas ni servidores propios.").font(.title3)
                step("1. Añade un enlace", "Copia una URL HTTP(S) directa de un archivo que tengas permiso para descargar. En Descargas, pégala y pulsa Añadir.", "link")
                step("2. Elige dónde guardarlo", "Por defecto se usa Descargas. En Mac puedes seleccionar una carpeta o dispositivo externo que controles.", "folder")
                step("3. Controla el progreso", "Pausa o reanuda desde la tarjeta. Usa un checksum SHA-256 si el proveedor publica uno. Si el servidor no permite reanudar, la descarga puede empezar de nuevo.", "pause.circle")
                step("4. Abre tus archivos", "En Archivos, puedes previsualizar y organizar archivos. No abras archivos desconocidos. La extracción ZIP/TAR es manual.", "doc")
                Text("Privacidad y seguridad").font(.headline)
                Text("Las descargas las inicia el usuario. No se conectan servidores NAS, ni se envían credenciales de forma automática. Los enlaces y el historial se guardan en este dispositivo. Respeta las licencias y permisos del contenido.").foregroundStyle(.secondary)
                Text("Puedes volver a esta guía desde Ayuda.").font(.callout)
                if let onDone {Button("Empezar",action:onDone).pabloPrimaryButton()}
            }.frame(maxWidth:620,alignment:.leading).padding(28)
        }.frame(minWidth:320,minHeight:420).navigationTitle("Ayuda")
    }
    private func step(_ title:String,_ detail:String,_ icon:String)->some View {
        HStack(alignment:.top,spacing:14){
            Image(systemName:icon).font(.title2).foregroundStyle(accent).frame(width:30).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:5){Text(title).font(.headline);Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
        }
    }
}
