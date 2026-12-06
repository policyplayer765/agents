// 20261027-aec: system-output reference for VoiceGate's echo canceller.
// A private CoreAudio process tap on the CURRENT DEFAULT OUTPUT device (everything that plays out of the speakers),
// mono mixdown, sent as <=480-sample float32 48 kHz datagrams to dir/ref.sock (same contract as mic.sock).
// Never touches the mic, never uses voice processing, never mutes or ducks: muteBehavior = unmuted.
import Foundation; import CoreAudio; import AudioToolbox; import AVFoundation

let refTapOn: Bool = (mgJSON["aec_ref"] as? Bool) ?? false
final class RefTap {
    var tapID = AudioObjectID(kAudioObjectUnknown), aggID = AudioObjectID(kAudioObjectUnknown)
    var procID: AudioDeviceIOProcID? = nil
    var fd: Int32 = -1; var sa = sockaddr_un()
    var sent = 0, fail = 0, cbs = 0, rate: Double = 0, chans: UInt32 = 0
    var outUID = ""
    var onSamples: ((UnsafePointer<Float>, Int) -> Void)? = nil
    let sockPath: String
    init(sockPath: String) { self.sockPath = sockPath }
    func openSock() {
        fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        let fl = fcntl(fd, F_GETFL); _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)
        sa.sun_family = sa_family_t(AF_UNIX)
        let p = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &sa.sun_path) { b in let n = min(p.count, b.count - 1); for i in 0..<n { b[i] = p[i] }; b[n] = 0 }
        sa.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    }
    func defaultOutput() -> AudioDeviceID? {
        var id = AudioDeviceID(0); var size = UInt32(4)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr && id != 0 ? id : nil
    }
    @discardableResult func start() -> Bool {
        stop()
        guard let out = defaultOutput() else { log("reftap: no default output"); return false }
        outUID = deviceUID(out)
        let desc = CATapDescription(__excludingProcesses: [], andDeviceUID: outUID, withStream: 0)
        desc.name = "micguard-aec-ref"; desc.isPrivate = true; desc.isMono = true; desc.isMixdown = true
        desc.muteBehavior = .unmuted
        var tid = AudioObjectID(kAudioObjectUnknown)
        var st = AudioHardwareCreateProcessTap(desc, &tid)
        guard st == noErr else { log("reftap: create tap on \(outUID) failed \(st)"); return false }
        tapID = tid
        var fmt = AudioStreamBasicDescription(); var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fa = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        st = AudioObjectGetPropertyData(tapID, &fa, 0, nil, &sz, &fmt)
        rate = fmt.mSampleRate; chans = fmt.mChannelsPerFrame
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "micguard-aec-ref", kAudioAggregateDeviceUIDKey: "com.example.micguard.aecref." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]]
        var aid = AudioObjectID(kAudioObjectUnknown)
        st = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aid)
        guard st == noErr else { log("reftap: aggregate failed \(st)"); stop(); return false }
        aggID = aid
        let q = DispatchQueue(label: "reftap", qos: .userInteractive)
        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, q) { [weak self] _, inData, _, _, _ in
            guard let self else { return }
            self.cbs += 1
            let l = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            guard let b = l.first, let d = b.mData else { return }
            let nch = Int(max(1, b.mNumberChannels)); let n = Int(b.mDataByteSize) / 4 / nch
            let p = d.assumingMemoryBound(to: Float.self)
            var mono = [Float](repeating: 0, count: n)
            if nch == 1 { for i in 0..<n { mono[i] = p[i] } } else { for i in 0..<n { var s: Float = 0; for c in 0..<nch { s += p[i * nch + c] }; mono[i] = s / Float(nch) } }
            mono.withUnsafeBufferPointer { mp in
                self.onSamples?(mp.baseAddress!, n)
                guard self.fd >= 0 else { return }
                var off = 0
                while off < n { let k = min(480, n - off)
                    let r = withUnsafePointer(to: &self.sa) { ap in ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { s in
                        sendto(self.fd, mp.baseAddress! + off, k * 4, 0, s, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
                    if r < 0 { self.fail += 1 } else { self.sent += 1 }
                    off += k }
            }
        }
        guard st == noErr, procID != nil else { log("reftap: ioproc failed \(st)"); stop(); return false }
        st = AudioDeviceStart(aggID, procID)
        guard st == noErr else { log("reftap: start failed \(st)"); stop(); return false }
        log("reftap: tapping output \(deviceName(out)) [\(outUID)] fmt \(rate) Hz x\(chans) -> \(sockPath)")
        if rate != 48000 { log("reftap: WARNING tap rate \(rate) != 48000; VoiceGate will ignore ref (raw analysis)") }
        return true
    }
    func stop() {
        if aggID != kAudioObjectUnknown, let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p) }
        procID = nil
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }
}

// TCC preflight for logging only (private TCC.framework symbol; 0 = granted, 1 = denied, 2 = not determined).
func audioCapturePreflight() -> Int32 {
    guard let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW), let s = dlsym(h, "TCCAccessPreflight") else { return -1 }
    typealias F = @convention(c) (CFString, CFDictionary?) -> Int32
    return unsafeBitCast(s, to: F.self)("kTCCServiceAudioCapture" as CFString, nil)
}

// --reftest <secs> <out.wav> [waitgrant]: isolated capture of the tap to a WAV (no socket); with waitgrant, poll TCC up to secs.
func refTest(_ a: [String]) -> Never {
    let secs = Double(a.count > 2 ? a[2] : "10") ?? 10, out = a.count > 3 ? a[3] : "/tmp/ref.wav"
    print("preflight before: \(audioCapturePreflight())")
    let t = RefTap(sockPath: "")
    var all = [Float](); let lk = NSLock()
    t.onSamples = { p, n in lk.lock(); all.append(contentsOf: UnsafeBufferPointer(start: p, count: n)); lk.unlock() }
    print("start: \(t.start()) rate \(t.rate) ch \(t.chans)")
    Thread.sleep(forTimeInterval: 0.8)
    // optional raw (non-VP) built-in mic capture for AEC measurement
    var micAll = [Float](); var micRate = 0.0; var eng: AVAudioEngine? = nil
    if a.contains("mic") {
        let e = AVAudioEngine(); let inp = e.inputNode
        if let uid = micUID, let dev = device(forUID: uid), let au = inp.audioUnit {
            var dv = dev; let st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dv, UInt32(MemoryLayout<AudioDeviceID>.size)); print("mic pin \(uid) st \(st)")
        }
        micRate = inp.inputFormat(forBus: 0).sampleRate
        inp.installTap(onBus: 0, bufferSize: 1024, format: nil) { b, _ in
            guard let c = b.floatChannelData else { return }
            lk.lock(); micAll.append(contentsOf: UnsafeBufferPointer(start: c[0], count: Int(b.frameLength))); lk.unlock()
        }
        e.prepare(); do { try e.start(); eng = e } catch { print("mic start err \(error)") }
        print("mic rate \(micRate)")
    }

    let t0 = Date()
    if a.contains("waitgrant") {
        while Date().timeIntervalSince(t0) < secs { let pf = audioCapturePreflight(); if pf == 0 || pf == 1 { print("preflight now \(pf) after \(Int(Date().timeIntervalSince(t0)))s"); break }; Thread.sleep(forTimeInterval: 2) }
    } else { Thread.sleep(forTimeInterval: secs) }
    t.stop(); eng?.stop()
    lk.lock(); let x = all; let mx = micAll; lk.unlock()
    if eng != nil { try? mx.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: out + ".mic")); print("mic samples \(mx.count) rate \(micRate)") }
    var pk: Float = 0, ss: Double = 0; for v in x { pk = max(pk, abs(v)); ss += Double(v * v) }
    print("callbacks \(t.cbs) samples \(x.count) peak \(pk) rms \(x.isEmpty ? 0 : sqrt(ss / Double(x.count))) preflight after: \(audioCapturePreflight())")
    // raw float32 little-endian dump (header-less) + rate in name
    let d = x.withUnsafeBufferPointer { Data(buffer: $0) }
    try? d.write(to: URL(fileURLWithPath: out))
    exit(0)
}

// Live: start before the mic engine (creating the private aggregate disturbs an already-running engine in-process),
// then supervise every 2 s on q: restart when the default output changes or callbacks stall; retry failures every 30 s.
// Failure only means VoiceGate gets no ref -> it falls back to raw analysis by itself.
var refTap: RefTap? = nil
func refTapLiveStart() {
    guard refTapOn else { return }
    let path = ((mgJSON["aec_ref_socket"] as? String) ?? "~/AgentsApp/micguard/ref.sock").replacingOccurrences(of: "~", with: NSHomeDirectory())
    let t = RefTap(sockPath: path); t.openSock(); refTap = t
    log("reftap: aec_ref on, TCC audio-capture preflight \(audioCapturePreflight()) (0=granted)")
    var ok = t.start(), lastTry = Date(), lastCbs = 0, stallN = 0, lastLog = Date()
    let tm = DispatchSource.makeTimerSource(queue: q)
    tm.schedule(deadline: .now() + 2, repeating: 2)
    tm.setEventHandler {
        let cur = t.defaultOutput().map { deviceUID($0) } ?? ""
        if ok {
            if cur != t.outUID { log("reftap: default output \(t.outUID) -> \(cur); restarting tap"); ok = t.start(); lastTry = Date(); lastCbs = t.cbs; return }
            if t.cbs == lastCbs { stallN += 1 } else { stallN = 0 }
            lastCbs = t.cbs
            if stallN >= 3 { log("reftap: no callbacks for 6 s; restarting tap"); stallN = 0; ok = t.start(); lastTry = Date() }
        } else if Date().timeIntervalSince(lastTry) >= 30 {
            lastTry = Date(); ok = t.start(); if !ok { log("reftap: start failed again; VoiceGate stays raw; retry in 30 s") }
        }
        if Date().timeIntervalSince(lastLog) >= 600 { lastLog = Date(); log("reftap: ok=\(ok) callbacks=\(t.cbs) sent=\(t.sent) sendfail=\(t.fail) out=\(t.outUID)") }
    }
    tm.resume(); refTapTimer = tm
}
var refTapTimer: DispatchSourceTimer? = nil
