# src/transport.nim
# Git remote ref transport for multi-host Vine strands.

import std/[os, osproc, strutils, json]
import config, redis_client

proc resolveRemoteName*(cfg: VineConfig, flagRemote: string = ""): string =
  let flag = flagRemote.strip()
  if flag.len > 0:
    return flag
  let cfgRemote = cfg.remoteName.strip()
  if cfgRemote.len > 0:
    return cfgRemote
  return "origin"

proc hasGitRemote*(repoDir: string, remoteName: string): bool =
  if repoDir.len == 0 or remoteName.len == 0 or not dirExists(repoDir):
    return false
  let (outp, code) = execCmdEx("git -C " & quoteShell(repoDir) & " remote get-url " & quoteShell(remoteName))
  return code == 0 and outp.strip().len > 0

proc resolveHeadCommit*(repoDir: string): string =
  if repoDir.len == 0 or not dirExists(repoDir):
    return ""
  let (outp, code) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-parse HEAD")
  if code == 0:
    return outp.strip()
  return ""

proc strandLatestRef*(taskId: string): string =
  "refs/vine/strands/" & taskId.strip().toLowerAscii & "/latest"

proc strandRoundRef*(taskId: string, round: int): string =
  "refs/vine/strands/" & taskId.strip().toLowerAscii & "/r" & $round

proc localRemoteRef*(taskId: string): string =
  "refs/vine/remote/" & taskId.strip().toLowerAscii & "/latest"

proc localRejectedRef*(taskId: string): string =
  "refs/vine/remote/" & taskId.strip().toLowerAscii & "/rejected"

proc isCommitReachableLocally*(repoDir: string, commitSha: string): bool =
  let sha = commitSha.strip()
  if repoDir.len == 0 or sha.len == 0 or not dirExists(repoDir):
    return false
  let (_, code) = execCmdEx("git -C " & quoteShell(repoDir) & " cat-file -e " & quoteShell(sha & "^{commit}"))
  return code == 0

proc canonicalGitRoot*(dir: string): string =
  if dir.len == 0 or not dirExists(dir):
    return ""
  let (cdOut, cdCode) = execCmdEx("git -C " & quoteShell(dir) & " rev-parse --git-common-dir")
  if cdCode != 0 or cdOut.strip().len == 0:
    return ""
  let rawC = cdOut.strip()
  let absC = if isAbsolute(rawC): rawC.normalizedPath else: (dir / rawC).normalizedPath
  if absC.splitPath.tail == ".git":
    return absC.parentDir().normalizedPath
  let (topOut, topCode) = execCmdEx("git -C " & quoteShell(dir) & " rev-parse --show-toplevel")
  if topCode == 0 and topOut.strip().len > 0:
    return topOut.strip().normalizedPath
  return absC

proc resolveLocalCanonicalRepoForStrand*(manifest: JsonNode, hintDir: string = ""): string =
  if manifest == nil or manifest.kind != JObject:
    return ""
  let targetRepoId = manifest.getOrDefault("repo_id").getStr("").strip().toLowerAscii
  let targetProject = manifest.getOrDefault("project").getStr("").strip().toLowerAscii
  let targetCanon = manifest.getOrDefault("canonical_repo").getStr("")

  var candidates: seq[string] = @[]
  if hintDir.len > 0 and dirExists(hintDir):
    let r = canonicalGitRoot(hintDir)
    if r.len > 0 and r notin candidates:
      candidates.add(r)
  let cwdRoot = canonicalGitRoot(getCurrentDir())
  if cwdRoot.len > 0 and cwdRoot notin candidates:
    candidates.add(cwdRoot)
  if targetProject.len > 0:
    let devBase = getProjectsBaseDir()
    let projDir = devBase / targetProject
    if dirExists(projDir):
      let r = canonicalGitRoot(projDir)
      if r.len > 0 and r notin candidates:
        candidates.add(r)

  for cand in candidates:
    let candRepoId = resolveRepoId(cand)
    if targetRepoId.len > 0:
      if candRepoId.len > 0 and candRepoId == targetRepoId:
        return cand
    elif isSameRepo("", cand, "", targetCanon, cand.splitPath.tail, targetProject):
      return cand
  return ""

proc pushStrandRef*(
  strandDir: string,
  remoteName: string,
  taskId: string,
  round: int,
  expectedOldSha: string = ""
): tuple[ok: bool, latestRef, roundRef, headCommit, err: string] =
  let headSha = resolveHeadCommit(strandDir)
  if headSha.len == 0:
    return (false, "", "", "", "Failed to resolve HEAD commit in strand '" & strandDir & "'")
  if round <= 0:
    return (false, "", "", headSha, "Invalid submit round " & $round & " for strand '" & taskId & "'")

  let rRef = strandRoundRef(taskId, round)
  let lRef = strandLatestRef(taskId)

  # 1. Push immutable round ref first (never force).
  let (rOut, rCode) = execCmdEx(
    "git -C " & quoteShell(strandDir) & " push --no-verify " & quoteShell(remoteName) &
    " " & quoteShell("HEAD:" & rRef)
  )
  if rCode != 0:
    return (false, lRef, rRef, headSha, "Failed to push immutable round ref '" & rRef & "' to '" & remoteName & "': " & rOut.strip())

  # 2. Update latest strand ref with strict compare-and-swap lease check (never blind --force).
  let leaseSpec = lRef & ":" & expectedOldSha.strip()
  let (lOut, lCode) = execCmdEx(
    "git -C " & quoteShell(strandDir) & " push --no-verify --force-with-lease=" & quoteShell(leaseSpec) &
    " " & quoteShell(remoteName) & " " & quoteShell("HEAD:" & lRef)
  )
  if lCode != 0:
    return (false, lRef, rRef, headSha, "Failed to push strand ref '" & lRef & "' to '" & remoteName & "' (lease " & leaseSpec & "): " & lOut.strip())

  return (true, lRef, rRef, headSha, "")

proc fetchStrandRef*(
  repoDir: string,
  remoteName: string,
  taskId: string,
  expectedHeadSha: string,
  lastRejectedSha: string = "",
  lastRejectedRef: string = "",
  remoteRefOverride: string = ""
): tuple[ok: bool, status, localRef, localRejRef, fetchedSha, err: string] =
  let rRef = if remoteRefOverride.strip().len > 0: remoteRefOverride.strip() else: strandLatestRef(taskId)
  let expSha = expectedHeadSha.strip()
  if expSha.len == 0:
    return (false, "remote_ref_missing", "", "", "", "Missing expected head_commit for remote strand '" & taskId & "'")
  if not hasGitRemote(repoDir, remoteName):
    return (false, "remote_fetch_failed", "", "", "", "Git remote '" & remoteName & "' not configured in repository '" & repoDir & "'")

  let lRef = localRemoteRef(taskId)
  let (fOut, fCode) = execCmdEx(
    "git -C " & quoteShell(repoDir) & " fetch --no-tags " & quoteShell(remoteName) &
    " " & quoteShell("+" & rRef & ":" & lRef)
  )
  if fCode != 0:
    return (false, "remote_fetch_failed", lRef, "", "", "Failed to fetch '" & rRef & "' from '" & remoteName & "': " & fOut.strip())

  let (revOut, revCode) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-parse " & quoteShell(lRef))
  if revCode != 0 or revOut.strip().len == 0:
    return (false, "remote_fetch_failed", lRef, "", "", "Failed to resolve fetched ref '" & lRef & "'")
  let fetchedSha = revOut.strip()
  if fetchedSha.toLowerAscii != expSha.toLowerAscii:
    return (
      false,
      "remote_ref_mismatch",
      lRef,
      "",
      fetchedSha,
      "remote_ref_mismatch: Fetched ref '" & rRef & "' points to " & fetchedSha & ", expected Redis head_commit " & expSha
    )

  var fetchedRejRef = ""
  let rejSha = lastRejectedSha.strip()
  let rejRef = lastRejectedRef.strip()
  if rejSha.len > 0 and not isCommitReachableLocally(repoDir, rejSha) and rejRef.len > 0:
    let candRejLocal = localRejectedRef(taskId)
    let (_, rfCode) = execCmdEx(
      "git -C " & quoteShell(repoDir) & " fetch --no-tags " & quoteShell(remoteName) &
      " " & quoteShell("+" & rejRef & ":" & candRejLocal)
    )
    if rfCode == 0 and isCommitReachableLocally(repoDir, rejSha):
      fetchedRejRef = candRejLocal

  return (true, "OK", lRef, fetchedRejRef, fetchedSha, "")

proc fetchBaseBranch*(
  repoDir: string,
  remoteName: string,
  baseBranch: string
): tuple[ok: bool, remoteTrackingRef, err: string] =
  let b = baseBranch.strip()
  if b.len == 0 or b == "HEAD":
    return (false, "", "Invalid base branch for fetch: '" & baseBranch & "'")
  if not hasGitRemote(repoDir, remoteName):
    return (false, "", "Git remote '" & remoteName & "' not configured in '" & repoDir & "'")
  let trackingRef = "refs/remotes/" & remoteName & "/" & b
  let (fOut, fCode) = execCmdEx(
    "git -C " & quoteShell(repoDir) & " fetch --no-tags " & quoteShell(remoteName) &
    " " & quoteShell("+" & "refs/heads/" & b & ":" & trackingRef)
  )
  if fCode != 0:
    return (false, "", "Failed to fetch base branch '" & b & "' from '" & remoteName & "': " & fOut.strip())
  return (true, trackingRef, "")

proc pushBaseBranch*(
  repoDir: string,
  remoteName: string,
  baseBranch: string
): tuple[ok: bool, err: string] =
  let b = baseBranch.strip()
  if b.len == 0 or b == "HEAD":
    return (false, "Invalid base branch for push: '" & baseBranch & "'")
  if not hasGitRemote(repoDir, remoteName):
    return (false, "Git remote '" & remoteName & "' not configured in '" & repoDir & "'")
  let (pOut, pCode) = execCmdEx(
    "git -C " & quoteShell(repoDir) & " push " & quoteShell(remoteName) &
    " " & quoteShell("refs/heads/" & b & ":refs/heads/" & b)
  )
  if pCode != 0:
    return (false, "Failed to push base branch '" & b & "' to '" & remoteName & "': " & pOut.strip())
  return (true, "")
