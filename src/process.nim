# /Users/eek/Development/vine/src/process.nim
# Process Tree Supervision & Timeout Rails for Vine.
# Ensures that hung tests or frozen subprocesses are terminated with SIGKILL
# across their entire process tree, leaving zero zombie processes or held ports.

import std/[os, osproc, times, strutils, strtabs]
when defined(posix):
  import std/posix
elif defined(windows):
  import std/streams

type
  ShellExecKind = enum
    sekOther
    sekWindowsShell

proc isWindowsShellName(nameLower: string): bool =
  nameLower in ["cmd", "cmd.exe", "powershell", "powershell.exe", "pwsh", "pwsh.exe"]

proc isCmdExeSwitchSegment(segLower: string): bool =
  if segLower in ["c", "k", "s", "q", "d", "a", "u", "x", "y", "r", "?",
                  "e:on", "e:off", "f:on", "f:off", "v:on", "v:off"]:
    return true
  if segLower.len == 4 and segLower[0] == 't' and segLower[1] == ':' and
     segLower[2] in HexDigits and segLower[3] in HexDigits:
    return true
  return false

proc classifyLeadingWindowsShell(command: string): ShellExecKind =
  ## Lexically parses the leading executable token per Windows CommandLineToArgvW
  ## quoting rules (`\"` parity via backslash count) and path/switch delimiters
  ## to classify whether `command` already invokes a Windows shell interpreter.
  var i = 0
  while i < command.len and command[i] in {' ', '\t', '\r', '\n'}:
    inc i
  if i >= command.len:
    return sekOther

  var segments: seq[string] = @[]
  var curSeg = ""
  var unquotedSlashBoundaryIdx = -1
  var inQuotes = false
  var backslashCount = 0

  while i < command.len:
    let c = command[i]
    if c == '\\':
      inc backslashCount
    elif c == '"':
      for _ in 0 ..< (backslashCount div 2):
        if curSeg.len > 0:
          segments.add(curSeg)
          curSeg = ""
      if (backslashCount mod 2) == 0:
        inQuotes = not inQuotes
      else:
        curSeg.add('"')
      backslashCount = 0
    else:
      for _ in 0 ..< backslashCount:
        if curSeg.len > 0:
          segments.add(curSeg)
          curSeg = ""
      backslashCount = 0
      if not inQuotes and c in {' ', '\t', '\r', '\n', '&', '|', '>', '<'}:
        break
      if c == '/':
        if not inQuotes and unquotedSlashBoundaryIdx == -1:
          unquotedSlashBoundaryIdx = segments.len
        if curSeg.len > 0:
          segments.add(curSeg)
          curSeg = ""
      else:
        curSeg.add(c)
    inc i

  for _ in 0 ..< backslashCount:
    if curSeg.len > 0:
      segments.add(curSeg)
      curSeg = ""
  if curSeg.len > 0:
    segments.add(curSeg)

  if segments.len == 0:
    return sekOther

  let baseLower = segments[^1].toLowerAscii()
  if isWindowsShellName(baseLower):
    return sekWindowsShell

  if unquotedSlashBoundaryIdx >= 0:
    for idx in 0 ..< segments.len - 1:
      let segLower = segments[idx].toLowerAscii()
      if idx >= unquotedSlashBoundaryIdx:
        if segLower in ["cmd.exe", "powershell.exe", "pwsh.exe"]:
          return sekWindowsShell
        if idx == 0 and segLower == "cmd":
          var allSwitches = true
          for swIdx in 1 ..< segments.len:
            if not isCmdExeSwitchSegment(segments[swIdx].toLowerAscii()):
              allSwitches = false
              break
          if allSwitches:
            return sekWindowsShell

  return sekOther

proc hasUnquotedWindowsShellOperator(command: string): bool =
  ## Finite-state scanner using Windows CommandLineToArgvW quote/backslash parity
  ## rules to detect unquoted shell chaining or redirection tokens (`&`, `|`, `>`, `<`).
  var inQuotes = false
  var backslashCount = 0
  for c in command:
    if c == '\\':
      inc backslashCount
    elif c == '"':
      if (backslashCount mod 2) == 0:
        inQuotes = not inQuotes
      backslashCount = 0
    else:
      backslashCount = 0
      if not inQuotes and c in {'&', '|', '>', '<'}:
        return true
  return false

proc wrapWindowsShellCommand*(command: string): string =
  ## On Windows, osproc.startProcess with poEvalCommand passes `command`
  ## directly to CreateProcessW without invoking cmd.exe (unlike POSIX,
  ## which invokes `/bin/sh -c command`). When a command contains unquoted shell
  ## chaining/redirection operators (`&`, `&&`, `||`, `|`, `>`, `<`) and its
  ## leading executable token is not already `cmd` or `powershell`/`pwsh`, wrap
  ## it as `cmd.exe /d /s /c "<command>"` so compound build/test commands
  ## execute identically across POSIX and Windows.
  if classifyLeadingWindowsShell(command) == sekWindowsShell:
    return command
  if hasUnquotedWindowsShellOperator(command):
    return "cmd.exe /d /s /c \"" & command & "\""
  return command

when defined(windows):
  proc drainWindowsOutput(p: Process, captured: var string, onlyAvailable: bool) =
    let outStream = p.outputStream
    if outStream == nil:
      return
    while (not onlyAvailable) or p.hasData():
      try:
        let chunk = outStream.readStr(4096)
        if chunk.len == 0: break
        captured.add(chunk)
      except CatchableError:
        break

proc getDescendantPids*(pid: int): seq[int] =
  result = @[]
  when defined(posix):
    var queue = @[pid]
    while queue.len > 0:
      let curr = queue[0]
      queue.delete(0)
      let (outp, code) = execCmdEx("pgrep -P " & $curr)
      if code == 0:
        for line in outp.splitLines():
          let t = line.strip()
          if t.len > 0:
            try:
              let childPid = parseInt(t)
              if childPid notin result and childPid != pid:
                result.add(childPid)
                queue.add(childPid)
            except CatchableError: discard
  else:
    discard

proc killProcessTree*(pid: int) =
  when defined(posix):
    let descendants = getDescendantPids(pid)
    for cpid in descendants:
      discard kill(cpid.Pid, SIGKILL)
    discard kill(-pid.Pid, SIGKILL)
    discard kill(pid.Pid, SIGKILL)
  elif defined(windows):
    discard execCmdEx("taskkill /F /T /PID " & $pid)
  else:
    discard

proc buildChildEnv(envOverrides: openArray[(string, string)], envUnset: openArray[string]): StringTableRef =
  if envOverrides.len == 0 and envUnset.len == 0:
    return nil
  let mode = when defined(windows): modeCaseInsensitive else: modeCaseSensitive
  result = newStringTable(mode)
  for k, v in envPairs():
    result[k] = v
  for k in envUnset:
    if result.hasKey(k):
      result.del(k)
  for (k, v) in envOverrides:
    result[k] = v

proc execCmdExWithTimeout*(
  command: string,
  timeoutSec: float = 180.0,
  workingDir: string = "",
  envOverrides: openArray[(string, string)] = @[],
  envUnset: openArray[string] = @[]
): tuple[output: string, exitCode: int, timedOut: bool, elapsedSec: float] =
  let t0 = getTime().toUnixFloat()
  let childEnv = buildChildEnv(envOverrides, envUnset)
  let effectiveCmd = when defined(windows): wrapWindowsShellCommand(command) else: command
  let p = startProcess(
    effectiveCmd,
    workingDir = workingDir,
    env = childEnv,
    options = {poStdErrToStdOut, poUsePath, poEvalCommand}
  )
  let pid = p.processID.int

  when defined(posix):
    discard setpgid(pid.Pid, pid.Pid)
    let fd = p.outputHandle.cint
    let flags = fcntl(fd, F_GETFL, 0)
    discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)
    var buf: array[4096, char]
  var captured = ""
  var timedOut = false
  var finalExitCode = -1

  while true:
    when defined(posix):
      let n = read(fd, addr buf[0], sizeof(buf))
      if n > 0:
        for i in 0 ..< n: captured.add(buf[i])
      elif n == 0:
        for _ in 0 ..< 10:
          finalExitCode = peekExitCode(p)
          if finalExitCode != -1:
            break
          discard p.waitForExit(50)
          finalExitCode = peekExitCode(p)
        break
      else:
        let err = osLastError().int
        if err != EAGAIN and err != EWOULDBLOCK:
          finalExitCode = peekExitCode(p)
          break
        finalExitCode = peekExitCode(p)
        if finalExitCode != -1:
          while true:
            let rem = read(fd, addr buf[0], sizeof(buf))
            if rem > 0:
              for i in 0 ..< rem: captured.add(buf[i])
            else: break
          break
    elif defined(windows):
      if p.hasData():
        try:
          let chunk = p.outputStream.readStr(4096)
          captured.add(chunk)
        except CatchableError: discard
      finalExitCode = peekExitCode(p)
      if finalExitCode != -1:
        drainWindowsOutput(p, captured, onlyAvailable = false)
        break
    else:
      finalExitCode = peekExitCode(p)
      if finalExitCode != -1:
        break

    let elapsed = getTime().toUnixFloat() - t0
    if timeoutSec > 0.0 and elapsed >= timeoutSec:
      timedOut = true
      break

    os.sleep(20)

  let elapsedSec = getTime().toUnixFloat() - t0

  if timedOut:
    killProcessTree(pid)
    p.kill()
    when defined(posix):
      while true:
        let rem = read(fd, addr buf[0], sizeof(buf))
        if rem > 0:
          for i in 0 ..< rem: captured.add(buf[i])
        else: break
    elif defined(windows):
      drainWindowsOutput(p, captured, onlyAvailable = true)
    close(p)
    return (captured, -1, true, elapsedSec)

  close(p)
  return (captured, finalExitCode, false, elapsedSec)
