import SwiftUI
import AVFoundation
import Network
import CryptoKit

@main struct Wh4MicApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

final class Mic: ObservableObject {
    @Published var running = false
    @Published var status = "Detenido"
    @Published var level: Float = 0
    var gain: Float = 1
    private var engine: AVAudioEngine?
    private let q = DispatchQueue(label: "wh4mic")
    private var conn: NWConnection?
    private var browser: NWBrowser?
    private var key = SymmetricKey(size: .bits256)
    private var pending: [Int16] = []
    private var pos = 0.0
    private var lastReply = Date()
    private var timer: Timer?
    private var suppress = true

    func start(code: String, suppress: Bool) {
        AVAudioApplication.requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else { self.status = "Activa el micrófono en Ajustes"; return }
                let clean = code.lowercased().trimmingCharacters(in: .whitespaces)
                self.q.sync { self.key = SymmetricKey(data: SHA256.hash(data: Data(clean.utf8))) }
                self.suppress = suppress
                self.running = true
                UIApplication.shared.isIdleTimerDisabled = false
                self.connect()
                self.startAudio()
                self.timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.check() }
            }
        }
    }

    func stop() {
        running = false
        timer?.invalidate()
        engine?.stop(); engine = nil
        browser?.cancel()
        q.sync { conn?.cancel(); conn = nil; pending = [] }
        try? AVAudioSession.sharedInstance().setActive(false)
        status = "Detenido"; level = 0
    }

    private func check() {
        if engine?.isRunning != true { startAudio() }
        if Date().timeIntervalSince(q.sync { lastReply }) > 4 {
            status = "Buscando el PC… revisa el código y el Wi-Fi"
            connect()
        }
    }

    private func connect() {
        browser?.cancel()
        q.sync { lastReply = Date() }
        let b = NWBrowser(for: .bonjour(type: "_wh4mic._udp", domain: nil), using: .udp)
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self, let found = results.first else { return }
            b?.cancel()
            self.conn?.cancel()
            let c = NWConnection(to: found.endpoint, using: .udp)
            self.conn = c
            c.start(queue: self.q)
            self.receive(c)
        }
        b.start(queue: q)
        browser = b
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let box = try? ChaChaPoly.SealedBox(combined: data),
               let plain = try? ChaChaPoly.open(box, using: self.key), plain.count == 8 {
                let sent = plain.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
                let now = UInt64(Date().timeIntervalSince1970 * 1e6)
                let ms = now > sent ? (now - sent) / 1000 : 0
                self.lastReply = Date()
                DispatchQueue.main.async { if self.running { self.status = "Conectado · red \(ms) ms" } }
            }
            if error == nil { self.receive(c) }
        }
    }

    private func startAudio() {
        engine?.stop()
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playAndRecord, mode: suppress ? .voiceChat : .default)
            try s.setPreferredSampleRate(48000)
            try s.setPreferredIOBufferDuration(0.01)
            try s.setActive(true)
            let e = AVAudioEngine()
            try e.inputNode.setVoiceProcessingEnabled(suppress)
            let format = e.inputNode.outputFormat(forBus: 0)
            let rate = format.sampleRate
            let sink = AVAudioSinkNode { [weak self] _, frames, list in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
                guard let self, let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let chunk = Array(UnsafeBufferPointer(start: p, count: Int(frames)))
                self.q.async { self.process(chunk, rate: rate) }
                return noErr
            }
            e.attach(sink)
            e.connect(e.inputNode, to: sink, format: format)
            try e.start()
            engine = e
        } catch { status = "Error de audio: \(error.localizedDescription)" }
    }

    private func process(_ input: [Float], rate: Double) {
        var peak: Float = 0
        while pos < Double(input.count) {
            let i = Int(pos), f = Float(pos - Double(i))
            let next = input[min(i + 1, input.count - 1)]
            let v = max(-1, min(1, (input[i] * (1 - f) + next * f) * gain))
            peak = max(peak, abs(v))
            pending.append(Int16(v * 32767))
            pos += rate / 48000
        }
        pos -= Double(input.count)
        while pending.count >= 480 {
            var seq = UInt64(Date().timeIntervalSince1970 * 1e6)
            var plain = Data(bytes: &seq, count: 8)
            pending.prefix(480).withUnsafeBufferPointer { plain.append(Data(buffer: $0)) }
            pending.removeFirst(480)
            if let box = try? ChaChaPoly.seal(plain, using: key) {
                conn?.send(content: box.combined, completion: .idempotent)
            }
        }
        DispatchQueue.main.async { self.level = self.running ? peak : 0 }
    }
}

struct ContentView: View {
    @StateObject private var mic = Mic()
    @AppStorage("code") private var code = ""
    @AppStorage("suppress") private var suppress = true
    @AppStorage("gain") private var gain = 1.0
    var body: some View {
        VStack(spacing: 24) {
            Text("Wh4Mic").font(.largeTitle.bold())
            Text(mic.status).foregroundStyle(.secondary)
            Button {
                mic.gain = Float(gain)
                mic.running ? mic.stop() : mic.start(code: code, suppress: suppress)
            } label: {
                Image(systemName: mic.running ? "stop.fill" : "mic.fill")
                    .font(.system(size: 56)).frame(width: 160, height: 160)
                    .background(mic.running ? Color.cyan : Color.white.opacity(0.1), in: Circle())
                    .foregroundStyle(.white)
            }.disabled(code.isEmpty)
            ProgressView(value: Double(mic.level))
            Toggle("Supresión de ruido", isOn: $suppress).disabled(mic.running)
            VStack {
                Text("Ganancia \(gain, specifier: "%.1f")×")
                Slider(value: $gain, in: 0.5...4)
            }
            TextField("Código del PC", text: $code).textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(mic.running)
        }
        .padding(32).tint(.cyan)
        .onChange(of: gain) { mic.gain = Float(gain) }
    }
}
