import SwiftUI
import Foundation

private let metadataMarker = "__HTTP_PING_METADATA__"

struct Probe: Identifiable {
    let id = UUID()
    let date: Date
    let status: Int?
    let exitCode: Int32
    let ip: String
    let dns: Double
    let tcp: Double
    let tls: Double
    let firstByte: Double
    let total: Double
    let details: String

    var succeeded: Bool { exitCode == 0 && (status ?? 0) < 400 }
    var statusText: String { status.map(String.init) ?? "Ошибка" }
}

@MainActor
final class Monitor: ObservableObject {
    @Published var running = false
    @Published var active = false
    @Published var records: [Probe] = []
    @Published var message = "Готово к проверке"

    private var timer: Timer?
    private var process: Process?
    private var generation = UUID()

    func start(urlString: String, interval: Int) {
        let address = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty else {
            message = "Укажите полный URL с http:// или https://"
            return
        }

        stop()
        records = []
        running = true
        message = "Проверка \(host)"
        generation = UUID()
        let runID = generation
        probe(address, runID: runID)
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(interval), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.probe(address, runID: runID) }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        running = false
        generation = UUID()
        if let process, process.isRunning { process.terminate() }
        process = nil
        active = false
        message = "Остановлено"
    }

    private func probe(_ address: String, runID: UUID) {
        guard running, !active, generation == runID else { return }
        active = true
        let started = Date()
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = [
            "--disable", "--silent", "--show-error", "--verbose", "--trace-time",
            "--location", "--max-redirs", "5", "--output", "/dev/null",
            "--connect-timeout", "5", "--max-time", "20",
            "--write-out",
            "\n\(metadataMarker)%{http_code}|%{remote_ip}|%{time_namelookup}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}\n",
            "--", address
        ]

        let stdout = Pipe()
        curl.standardOutput = stdout
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("http-ping-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let logHandle = FileHandle(forWritingAtPath: logURL.path) else {
            active = false
            message = "Не удалось создать временный лог"
            return
        }
        curl.standardError = logHandle
        process = curl

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var launchError: String?
            do {
                try curl.run()
                curl.waitUntilExit()
            } catch {
                launchError = error.localizedDescription
            }
            try? logHandle.close()
            let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let verbose = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(at: logURL)
            let exitCode = launchError == nil ? curl.terminationStatus : -1

            Task { @MainActor [weak self] in
                guard let self, self.generation == runID else { return }
                self.process = nil
                self.active = false
                let fields = output.components(separatedBy: metadataMarker).last?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: "|") ?? []
                func field(_ index: Int) -> String { fields.indices.contains(index) ? fields[index] : "" }
                let code = Int(field(0)).flatMap { $0 == 0 ? nil : $0 }
                let details = "URL: \(address)\nВремя: \(started.formatted(date: .numeric, time: .standard))\nКод выхода curl: \(exitCode)\n\n" +
                    (launchError.map { "Ошибка запуска: \($0)\n\n" } ?? "") + verbose
                let result = Probe(
                    date: started, status: code, exitCode: exitCode, ip: field(1),
                    dns: Double(field(2)) ?? 0, tcp: Double(field(3)) ?? 0,
                    tls: Double(field(4)) ?? 0, firstByte: Double(field(5)) ?? 0,
                    total: Double(field(6)) ?? 0, details: details
                )
                self.records.insert(result, at: 0)
                if self.records.count > 200 { self.records.removeLast() }
                self.message = result.succeeded ? "Ответ получен" : "Проблема с ответом"
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var monitor = Monitor()
    @State private var address = "https://example.com/"
    @State private var interval = 2
    @State private var selectedID: UUID?

    private var selected: Probe? {
        monitor.records.first { $0.id == selectedID } ?? monitor.records.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("HTTP Пинг").font(.title2.bold())
                Spacer()
                Text(monitor.message).foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                TextField("https://example.com/", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .disabled(monitor.running)
                    .onSubmit { if !monitor.running { monitor.start(urlString: address, interval: interval) } }
                Stepper("Каждые \(interval) с", value: $interval, in: 1...60)
                    .frame(width: 150)
                    .disabled(monitor.running)
                Button(monitor.running ? "Остановить" : "Начать") {
                    if monitor.running { monitor.stop() }
                    else { monitor.start(urlString: address, interval: interval) }
                }
                .buttonStyle(.borderedProminent)
            }

            if let latest = monitor.records.first {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text(latest.statusText)
                        .font(.system(size: 36, weight: .bold, design: .rounded))
                        .foregroundStyle(latest.succeeded ? .green : .red)
                    Text("Всего \(milliseconds(latest.total)) мс")
                        .font(.title3.monospacedDigit())
                    Text("Первый байт \(milliseconds(latest.firstByte)) мс")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if monitor.active { ProgressView().controlSize(.small) }
                }
            } else {
                Text("Результаты появятся после первого запроса")
                    .foregroundStyle(.secondary)
                    .frame(height: 44)
            }

            Text("Последние запросы").font(.headline)
            List(selection: $selectedID) {
                ForEach(monitor.records) { item in
                    HStack(spacing: 12) {
                        Circle().fill(item.succeeded ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(item.date.formatted(date: .omitted, time: .standard))
                            .frame(width: 85, alignment: .leading)
                        Text(item.statusText).frame(width: 65, alignment: .leading)
                        Text("\(milliseconds(item.total)) мс")
                            .frame(width: 95, alignment: .trailing)
                        Text(item.ip.isEmpty ? "—" : item.ip)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .font(.system(.body, design: .monospaced))
                    .tag(item.id)
                }
            }
            .frame(minHeight: 150)

            HStack {
                Text("Подробности curl -v").font(.headline)
                Spacer()
                if let selected {
                    Text("DNS \(milliseconds(selected.dns)) · TCP \(milliseconds(selected.tcp)) · TLS \(milliseconds(selected.tls)) · TTFB \(milliseconds(selected.firstByte)) мс")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView {
                Text(selected?.details ?? "Выберите запрос в списке")
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .frame(minHeight: 170)
        }
        .padding(18)
        .frame(minWidth: 800, minHeight: 570)
        .onChange(of: monitor.records.count) { _, _ in
            selectedID = monitor.records.first?.id
        }
        .onDisappear { monitor.stop() }
    }
}

private func milliseconds(_ seconds: Double) -> String {
    String(format: "%.0f", seconds * 1000)
}

@main
struct HTTPPingApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
