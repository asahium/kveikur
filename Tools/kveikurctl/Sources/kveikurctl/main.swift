import Foundation
import KveikurCore

let usage = """
usage: kveikurctl <command> [argument]
  status
  play
  pause
  next
  previous
  now-playing
  queue
  search <query>
  play-album <name>
  like current
"""

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, command != "-h", command != "--help" else {
    fputs(usage + "\n", stderr)
    exit(args.isEmpty ? 1 : 0)
}
let argument = args.dropFirst().joined(separator: " ")
let request = ControlRequest(command: command, argument: argument.isEmpty ? nil : argument)
do {
    let response = try ControlClient.send(request)
    if let text = response.text, !text.isEmpty { print(text) }
    exit(response.ok ? 0 : 1)
} catch ControlError.notRunning {
    fputs("Kveikur is not running\n", stderr)
    exit(1)
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
