#if os(macOS)
import AppKit
import Foundation
import CryptoKit
@main struct LifecycleSmoke{
    @MainActor static func main() {
        let args=CommandLine.arguments,root=URL(fileURLWithPath:args[1]),phase=args[3]
        let app=NSApplication.shared,lifecycle=DownloadLifecycle()
        app.delegate=lifecycle;app.setActivationPolicy(.accessory)
        let manager=LocalDownloadManager(base:root.appendingPathComponent("queue"),folder:root.appendingPathComponent("files"),preferences:false,notifications:false,monitorNetwork:false)
        let expected=SHA256.hash(data:Data((0..<12288).flatMap{_ in (0..<256).map(UInt8.init)})).map{String(format:"%02x",$0)}.joined()
        let w=NSWindow(contentRect:NSRect(x:-5000,y:-5000,width:150,height:150),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        w.isReleasedWhenClosed=false
        w.orderFront(nil)
        Task{@MainActor in
            if phase=="first"{
                var options=LocalOptions(folder:manager.defaultFolder);options.checksum=expected;options.name="lifecycle.bin";options.limitKB=256
                guard manager.enqueue(["http://127.0.0.1:\(args[2])/slow.bin"],options:options) else{exit(1)}
                for _ in 0..<100{if manager.jobs.first?.bytes ?? 0>0{break};try? await Task.sleep(for:.milliseconds(50))}
                let before=manager.jobs.first?.bytes ?? 0
                w.close()
                guard lifecycle.applicationShouldTerminateAfterLastWindowClosed(app)==false else{exit(2)}
                for _ in 0..<60{if manager.jobs.first?.bytes ?? 0>before{break};try? await Task.sleep(for:.milliseconds(50))}
                guard manager.jobs.first?.bytes ?? 0>before else{exit(3)}
                w.orderFront(nil)
                guard !manager.jobs.isEmpty else{exit(4)}
                print("PASS window close → transfer advanced → reopen");fflush(stdout)
                // Test unexpected process exit with durable checkpoint, without contacting real app.
                try? await Task.sleep(for:.seconds(1.3));_exit(0)
            }else{
                guard manager.jobs.count==1 else{exit(5)}
                for _ in 0..<600{
                    guard let job=manager.jobs.first else{exit(6)}
                    if job.status == .error{print(job.error ?? "error");exit(7)}
                    if job.status == .complete{
                        guard let file=job.result,(try? Data(contentsOf:file).count)==3145728,job.checksumActual==expected else{exit(8)}
                        print("PASS crashed isolated process resumed and verified 3MiB");fflush(stdout);exit(0)
                    }
                    try? await Task.sleep(for:.milliseconds(50))
                }
                exit(9)
            }
        }
        app.run()
        withExtendedLifetime((manager,lifecycle,w)){}
    }
}
#endif
