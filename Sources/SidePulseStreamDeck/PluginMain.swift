import Foundation
import SidePulseCore

public enum StreamDeckPluginMain {
    /// build-app.sh runs this to draw the images the manifest names.
    public static let writeAssetsFlag = "--write-assets"

    /// `arguments` excludes the program name, like `SidePulseCLI.main`.
    public static func main(_ arguments: [String]) -> Int32 {
        if arguments.first == writeAssetsFlag, arguments.count == 2 {
            do {
                try PluginAssets.write(to: URL(fileURLWithPath: arguments[1], isDirectory: true))
                return 0
            } catch {
                FileHandle.standardError.write(Data("error: \(ErrorText.describe(error))\n".utf8))
                return 1
            }
        }
        guard let parsed = StreamDeckArguments.parse(arguments) else {
            FileHandle.standardError.write(Data("""
                usage: sidepulse-streamdeck -port PORT -pluginUUID UUID -registerEvent EVENT [-info JSON]
                       sidepulse-streamdeck \(writeAssetsFlag) DIR
                Stream Deck starts this plugin itself; install it from Settings \u{203A} General in SidePulse.

                """.utf8))
            return 2
        }
        run(parsed)
    }

    private static func run(_ arguments: StreamDeckArguments) -> Never {
        let paths = SidePulsePaths.current
        let socket = StreamDeckSocket(port: arguments.port)
        let plugin = StatusPlugin(output: socket, source: .live(paths: paths), opener: .live(paths: paths))
        socket.onEvent = { plugin.handle($0) }
        socket.onClose = { exit(0) }
        socket.connect(register: StreamDeckCommand.register(event: arguments.registerEvent, uuid: arguments.pluginUUID))

        // Watched through Stream Deck's folder, whose link follows an app that moved.
        var watcher = ExecutableWatcher(path: paths.streamDeckPluginDir.appendingPathComponent(StreamDeckPlugin.executableLink).path)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + ExecutableWatcher.interval, repeating: ExecutableWatcher.interval, leeway: .seconds(1))
        timer.setEventHandler { if watcher.wasReplaced() { exit(0) } }
        timer.resume()
        dispatchMain()
    }
}
