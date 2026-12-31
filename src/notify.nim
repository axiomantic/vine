# src/notify.nim
# Vine Strand Lifecycle Notifications with Orchestrator Awareness and Project Multicast Fallback.

import std/[os, osproc, strutils, json]

proc rhizoEnvPrefix*(): string =
  if getEnv("RHIZO_REDIS_URL", "").strip().len == 0:
    let vUrl = getEnv("VINE_REDIS_URL", "").strip()
    if vUrl.len > 0:
      return "RHIZO_REDIS_URL=" & quoteShell(vUrl) & " "
  return ""

proc isRhizoAvailable*(): bool =
  findExe("rhizo").len > 0

proc isNotificationsDisabled*(noNotify: bool = false): bool =
  if noNotify: return true
  let envVal = getEnv("VINE_NO_NOTIFY", "").strip().toLowerAscii
  return envVal in ["1", "true", "yes", "on"]

proc isAgentActive*(agentName: string): bool =
  if agentName.len == 0 or not isRhizoAvailable(): return false

  # First try exact codename query via rhizo who <agentName> --json
  let (outp, code) = execCmdEx(rhizoEnvPrefix() & "rhizo who " & quoteShell(agentName) & " --json")
  if code == 0 and outp.strip().len > 0:
    try:
      let node = parseJson(outp)
      if node.kind == JArray and node.len > 0:
        for item in node:
          let ag = item.getOrDefault("agent").getStr("")
          if ag.toLowerAscii == agentName.toLowerAscii:
            let status = item.getOrDefault("status").getStr("").toUpperAscii
            let listener = item.getOrDefault("listener").getStr("").toUpperAscii
            if status in ["ACTIVE", "BUSY"] or listener in ["LISTENING", "DETACHED"]:
              return true
      elif node.kind == JObject:
        let ag = node.getOrDefault("agent").getStr("")
        if ag.toLowerAscii == agentName.toLowerAscii:
          let status = node.getOrDefault("status").getStr("").toUpperAscii
          let listener = node.getOrDefault("listener").getStr("").toUpperAscii
          if status in ["ACTIVE", "BUSY"] or listener in ["LISTENING", "DETACHED"]:
            return true
    except CatchableError:
      discard

  # Fallback to rhizo who --all --json in case exact query didn't match or failed
  let (allOut, allCode) = execCmdEx(rhizoEnvPrefix() & "rhizo who --all --json")
  if allCode == 0 and allOut.strip().len > 0:
    try:
      let roster = parseJson(allOut)
      if roster.kind == JArray:
        for entry in roster:
          let agentNameFromRoster = entry.getOrDefault("agent").getStr("")
          if agentNameFromRoster.toLowerAscii == agentName.toLowerAscii:
            let status = entry.getOrDefault("status").getStr("").toUpperAscii
            let listener = entry.getOrDefault("listener").getStr("").toUpperAscii
            if status in ["ACTIVE", "BUSY"] or listener in ["LISTENING", "DETACHED"]:
              return true
    except CatchableError:
      discard

  return false

proc isOrchestratorActive*(orchestrator: string): bool =
  isAgentActive(orchestrator)

proc queryActiveProjectAuditors*(project: string): seq[string] =
  result = @[]
  if project.len == 0 or not isRhizoAvailable(): return result
  let (allOut, allCode) = execCmdEx(rhizoEnvPrefix() & "rhizo who --all --json")
  if allCode != 0 or allOut.strip().len == 0:
    return result
  let projLower = project.toLowerAscii
  var seen: seq[string] = @[]
  try:
    let roster = parseJson(allOut)
    if roster.kind != JArray:
      return result
    for entry in roster:
      if entry.kind != JObject: continue
      let entryProj = entry.getOrDefault("project").getStr("").strip().toLowerAscii
      if entryProj != projLower: continue
      let agentName = entry.getOrDefault("agent").getStr("").strip()
      if agentName.len == 0: continue
      let status = entry.getOrDefault("status").getStr("").toUpperAscii
      let listener = entry.getOrDefault("listener").getStr("").toUpperAscii
      if not (status in ["ACTIVE", "BUSY"] or listener in ["LISTENING", "DETACHED"]):
        continue
      var isAuditor = false
      let tagsNode = entry.getOrDefault("tags")
      if tagsNode != nil:
        if tagsNode.kind == JArray:
          for t in tagsNode:
            if t.getStr("").strip().toLowerAscii == "auditor":
              isAuditor = true
              break
        elif tagsNode.kind == JString:
          for part in tagsNode.getStr("").split(','):
            if part.strip().toLowerAscii == "auditor":
              isAuditor = true
              break
      if not isAuditor:
        let roleLower = entry.getOrDefault("role").getStr("").toLowerAscii
        if "audit" in roleLower or "audit" in agentName.toLowerAscii:
          isAuditor = true
      if isAuditor:
        let agentLower = agentName.toLowerAscii
        if agentLower notin seen:
          seen.add(agentLower)
          result.add(agentName)
  except CatchableError:
    discard

proc queryElectedLeader*(project: string): string =
  if project.len == 0 or not isRhizoAvailable(): return ""
  let role = "orchestrator:" & project
  let cmd = rhizoEnvPrefix() & "rhizo leader status " & quoteShell(role)
  let (outp, code) = execCmdEx(cmd)
  if code == 0 and outp.strip().len > 0:
    try:
      let node = parseJson(outp)
      if node.kind == JObject and node.getOrDefault("status").getStr("") == "active":
        return node.getOrDefault("leader").getStr("")
    except CatchableError:
      discard
  return ""

proc sendRhizoDirect*(target: string, subject: string, bodyJson: string, project: string = "", sender: string = ""): bool =
  if not isRhizoAvailable() or target.len == 0: return false
  let effSender = if sender.len > 0: sender
                  elif getEnv("RHIZO_AGENT_NAME").len > 0: getEnv("RHIZO_AGENT_NAME")
                  else: "system:vine"
  var cmd = rhizoEnvPrefix() & "RHIZO_AGENT_NAME=" & quoteShell(effSender) & " rhizo "
  if project.len > 0:
    cmd &= "--project " & quoteShell(project) & " "
  cmd &= "send --to " & quoteShell(target) & " --subject " & quoteShell(subject) & " --body " & quoteShell(bodyJson) & " --skip-gate"
  let (_, code) = execCmdEx(cmd)
  return code == 0

proc sendRhizoMulticast*(project: string, subject: string, bodyJson: string, sender: string = ""): bool =
  if not isRhizoAvailable(): return false
  let targetTag = if project.len > 0: project else: "vine"
  let effSender = if sender.len > 0: sender
                  elif getEnv("RHIZO_AGENT_NAME").len > 0: getEnv("RHIZO_AGENT_NAME")
                  else: "system:vine"
  var cmd = rhizoEnvPrefix() & "RHIZO_AGENT_NAME=" & quoteShell(effSender) & " rhizo "
  if project.len > 0:
    cmd &= "--project " & quoteShell(project) & " "
  cmd &= "broadcast --tags " & quoteShell(targetTag) & " --subject " & quoteShell(subject) & " --body " & quoteShell(bodyJson)
  let (_, code) = execCmdEx(cmd)
  return code == 0

proc buildStrandNotificationPayload*(
  manifest: JsonNode,
  event: string,
  details: JsonNode = nil
): tuple[subject: string, payload: JsonNode, project, author, auditor, orchestrator, createdBy: string] =
  let taskId = if manifest != nil and manifest.hasKey("task_id"): manifest["task_id"].getStr("")
               elif details != nil and details.hasKey("task_id"): details["task_id"].getStr("")
               else: "unknown-task"

  var project = if manifest != nil and manifest.hasKey("project"): manifest["project"].getStr("")
                elif details != nil and details.hasKey("project"): details["project"].getStr("")
                else: ""
  if project.len == 0:
    project = "vine"

  let strandPath = if manifest != nil and manifest.hasKey("strand_path"): manifest["strand_path"].getStr("")
                   elif details != nil and details.hasKey("strand_path"): details["strand_path"].getStr("")
                   else: ""

  let branch = if manifest != nil and manifest.hasKey("branch"): manifest["branch"].getStr("")
               elif details != nil and details.hasKey("branch"): details["branch"].getStr("")
               else: ""

  let baseBranch = if manifest != nil and manifest.hasKey("base_branch"): manifest["base_branch"].getStr("main")
                   elif details != nil and details.hasKey("base_branch"): details["base_branch"].getStr("main")
                   else: "main"

  let author = if manifest != nil and manifest.hasKey("author"): manifest["author"].getStr("")
               elif manifest != nil and manifest.hasKey("worker"): manifest["worker"].getStr("")
               elif manifest != nil and manifest.hasKey("worker_name"): manifest["worker_name"].getStr("")
               elif details != nil and details.hasKey("author"): details["author"].getStr("")
               else: ""

  let auditor = if manifest != nil and manifest.hasKey("auditor"): manifest["auditor"].getStr("")
                elif details != nil and details.hasKey("auditor"): details["auditor"].getStr("")
                else: ""

  let orchestrator = if manifest != nil and manifest.hasKey("orchestrator"): manifest["orchestrator"].getStr("")
                     elif manifest != nil and manifest.hasKey("orch_name"): manifest["orch_name"].getStr("")
                     elif details != nil and details.hasKey("orchestrator"): details["orchestrator"].getStr("")
                     else: ""

  let createdBy = if manifest != nil and manifest.hasKey("created_by"): manifest["created_by"].getStr("")
                  elif details != nil and details.hasKey("created_by"): details["created_by"].getStr("")
                  else: ""

  let gateToken = if manifest != nil and manifest.hasKey("gate_token"): manifest["gate_token"].getStr("")
                  elif details != nil and details.hasKey("gate_token"): details["gate_token"].getStr("")
                  else: ""

  let mergeTreeSha = if manifest != nil and manifest.hasKey("merge_tree_sha"): manifest["merge_tree_sha"].getStr("")
                     elif details != nil and details.hasKey("merge_tree_sha"): details["merge_tree_sha"].getStr("")
                     else: ""

  let headCommit = if details != nil and details.hasKey("head_commit") and details["head_commit"].getStr("").len > 0: details["head_commit"].getStr("")
                   elif manifest != nil and manifest.hasKey("head_commit"): manifest["head_commit"].getStr("")
                   else: ""

  let remoteName = if details != nil and details.hasKey("remote_name") and details["remote_name"].getStr("").len > 0: details["remote_name"].getStr("")
                   elif manifest != nil and manifest.hasKey("remote_name"): manifest["remote_name"].getStr("")
                   else: ""

  let remoteRef = if details != nil and details.hasKey("remote_ref") and details["remote_ref"].getStr("").len > 0: details["remote_ref"].getStr("")
                  elif manifest != nil and manifest.hasKey("remote_ref"): manifest["remote_ref"].getStr("")
                  else: ""

  let remoteRoundRef = if details != nil and details.hasKey("remote_round_ref") and details["remote_round_ref"].getStr("").len > 0: details["remote_round_ref"].getStr("")
                       elif manifest != nil and manifest.hasKey("remote_round_ref"): manifest["remote_round_ref"].getStr("")
                       else: ""

  let submitRound = if details != nil and details.hasKey("submit_round"):
                      (if details["submit_round"].kind == JInt: $details["submit_round"].getInt() else: details["submit_round"].getStr(""))
                    elif manifest != nil and manifest.hasKey("submit_round"):
                      (if manifest["submit_round"].kind == JInt: $manifest["submit_round"].getInt() else: manifest["submit_round"].getStr(""))
                    else: ""

  let auditToken = if manifest != nil and manifest.hasKey("audit_token"): manifest["audit_token"].getStr("")
                   elif details != nil and details.hasKey("audit_token"): details["audit_token"].getStr("")
                   else: ""

  var subject = ""
  var payload = newJObject()
  payload["event"] = %event
  payload["task_id"] = %taskId
  payload["project"] = %project
  if strandPath.len > 0: payload["strand_path"] = %strandPath
  if branch.len > 0: payload["branch"] = %branch
  if baseBranch.len > 0: payload["base_branch"] = %baseBranch
  if author.len > 0: payload["author"] = %author
  if createdBy.len > 0: payload["created_by"] = %createdBy
  if headCommit.len > 0: payload["head_commit"] = %headCommit
  if remoteName.len > 0: payload["remote_name"] = %remoteName
  if remoteRef.len > 0: payload["remote_ref"] = %remoteRef
  if remoteRoundRef.len > 0: payload["remote_round_ref"] = %remoteRoundRef
  if submitRound.len > 0 and submitRound != "0": payload["submit_round"] = %submitRound

  case event
  of "STRAND_SUBMITTED":
    subject = "STRAND_SUBMITTED: " & taskId & " (Keys 1 & 2 Passed)"
    payload["status"] = %"READY_FOR_AUDIT"
    if orchestrator.len > 0: payload["orchestrator"] = %orchestrator
    if createdBy.len > 0: payload["created_by"] = %createdBy
    if gateToken.len > 0: payload["gate_token"] = %gateToken
    if mergeTreeSha.len > 0: payload["merge_tree_sha"] = %mergeTreeSha
    if details != nil and details.hasKey("gate_report_path") and details["gate_report_path"].getStr("").len > 0:
      payload["gate_report_path"] = details["gate_report_path"]
    var traceRefVal: JsonNode = nil
    if details != nil and details.hasKey("trace_ref") and details["trace_ref"].kind != JNull:
      traceRefVal = details["trace_ref"]
    elif manifest != nil and manifest.hasKey("trace_ref") and manifest["trace_ref"].kind != JNull:
      traceRefVal = manifest["trace_ref"]
    if traceRefVal != nil:
      if traceRefVal.kind == JString:
        let s = traceRefVal.getStr("").strip()
        if s.len > 0:
          try: payload["trace_ref"] = parseJson(s)
          except CatchableError: payload["trace_ref"] = %s
      else:
        payload["trace_ref"] = traceRefVal
    let traceRefSha = if details != nil and details.hasKey("trace_ref_sha256"): details["trace_ref_sha256"].getStr("")
                      elif manifest != nil and manifest.hasKey("trace_ref_sha256"): manifest["trace_ref_sha256"].getStr("")
                      else: ""
    if traceRefSha.len > 0:
      payload["trace_ref_sha256"] = %traceRefSha
    var contractAmended = false
    if details != nil and details.hasKey("contract_amended"):
      let ca = details["contract_amended"]
      contractAmended = (ca.kind == JBool and ca.getBool()) or (ca.kind == JString and ca.getStr("").toLowerAscii == "true")
    elif manifest != nil and manifest.hasKey("contract_amended"):
      let ca = manifest["contract_amended"]
      contractAmended = (ca.kind == JBool and ca.getBool()) or (ca.kind == JString and ca.getStr("").toLowerAscii == "true")
    if contractAmended:
      payload["contract_amended"] = %true
      var amendedNode: JsonNode = nil
      if details != nil and details.hasKey("amended_sealed_paths") and details["amended_sealed_paths"].kind == JArray and details["amended_sealed_paths"].len > 0:
        amendedNode = details["amended_sealed_paths"]
      elif manifest != nil and manifest.hasKey("amended_sealed_paths"):
        if manifest["amended_sealed_paths"].kind == JArray and manifest["amended_sealed_paths"].len > 0:
          amendedNode = manifest["amended_sealed_paths"]
        elif manifest["amended_sealed_paths"].kind == JString and manifest["amended_sealed_paths"].getStr("").strip().len > 0:
          try:
            let parsed = parseJson(manifest["amended_sealed_paths"].getStr(""))
            if parsed.kind == JArray and parsed.len > 0:
              amendedNode = parsed
          except CatchableError: discard
      if amendedNode != nil:
        payload["amended_sealed_paths"] = amendedNode

  of "AUDIT_RATIFIED":
    subject = "AUDIT_RATIFIED: " & taskId & " (Key 3 Gate Passed)"
    payload["status"] = %"AUDIT_RATIFIED"
    if auditor.len > 0: payload["auditor"] = %auditor
    if auditToken.len > 0: payload["audit_token"] = %auditToken
    if gateToken.len > 0: payload["gate_token"] = %gateToken
    if mergeTreeSha.len > 0: payload["merge_tree_sha"] = %mergeTreeSha

  of "AUDIT_REJECTED":
    subject = "AUDIT_REJECTED: " & taskId & " (Rework Required)"
    payload["status"] = %"AUDIT_REJECTED"
    if auditor.len > 0: payload["auditor"] = %auditor
    let reason = if details != nil and details.hasKey("rejection_reason"): details["rejection_reason"].getStr("")
                 elif manifest != nil and manifest.hasKey("rejection_reason"): manifest["rejection_reason"].getStr("")
                 else: "Defects detected during adversarial review."
    payload["reason"] = %reason
    let findings = if details != nil and details.hasKey("findings"): details["findings"].getStr("")
                   elif manifest != nil and manifest.hasKey("findings"): manifest["findings"].getStr("")
                   else: ""
    if findings.len > 0: payload["findings"] = %findings
    let lastRejectedRef = if details != nil and details.hasKey("last_rejected_ref") and details["last_rejected_ref"].getStr("").len > 0: details["last_rejected_ref"].getStr("")
                          elif manifest != nil and manifest.hasKey("last_rejected_ref"): manifest["last_rejected_ref"].getStr("")
                          else: ""
    if lastRejectedRef.len > 0: payload["last_rejected_ref"] = %lastRejectedRef
    var defectsNode: JsonNode = nil
    if details != nil and details.hasKey("defect_codes") and details["defect_codes"].kind == JArray and details["defect_codes"].len > 0:
      defectsNode = details["defect_codes"]
    elif manifest != nil and manifest.hasKey("defect_codes"):
      if manifest["defect_codes"].kind == JArray and manifest["defect_codes"].len > 0:
        defectsNode = manifest["defect_codes"]
      elif manifest["defect_codes"].kind == JString and manifest["defect_codes"].getStr("").strip().len > 0:
        try:
          let parsed = parseJson(manifest["defect_codes"].getStr(""))
          if parsed.kind == JArray and parsed.len > 0:
            defectsNode = parsed
        except CatchableError: discard
    if defectsNode != nil:
      payload["defect_codes"] = defectsNode

  of "STRAND_WOVEN":
    subject = "STRAND_WOVEN: " & taskId & " (Trunk Integration Complete)"
    payload["status"] = %"WOVEN"
    let canonicalRepo = if details != nil and details.hasKey("canonical_repo"): details["canonical_repo"].getStr("")
                        elif manifest != nil and manifest.hasKey("canonical_repo"): manifest["canonical_repo"].getStr("")
                        else: ""
    if canonicalRepo.len > 0: payload["canonical_repo"] = %canonicalRepo
    if auditor.len > 0: payload["auditor"] = %auditor

  else:
    subject = "STRAND_EVENT: " & taskId & " (" & event & ")"
    payload["status"] = %(if manifest != nil and manifest.hasKey("status"): manifest["status"].getStr("") else: event)

  if event in ["AUDIT_RATIFIED", "AUDIT_REJECTED"]:
    if details != nil:
      for key in ["audit_report_path", "audit_latest_path", "audit_round"]:
        if details.hasKey(key):
          payload[key] = details[key]
    if details != nil and details.hasKey("gate_report_path") and details["gate_report_path"].getStr("").len > 0:
      payload["gate_report_path"] = details["gate_report_path"]
    elif manifest != nil and manifest.hasKey("gate_report_path") and manifest["gate_report_path"].getStr("").len > 0:
      payload["gate_report_path"] = manifest["gate_report_path"]

  return (subject, payload, project, author, auditor, orchestrator, createdBy)

proc notifyStrandEvent*(
  manifest: JsonNode,
  event: string,
  details: JsonNode = nil,
  noNotify: bool = false
): JsonNode =
  var res = newJObject()
  res["event"] = %event
  res["dispatched"] = %false

  if isNotificationsDisabled(noNotify):
    res["status"] = %"skipped_disabled"
    return res

  if not isRhizoAvailable():
    res["status"] = %"skipped_rhizo_unavailable"
    return res

  try:
    let msg = buildStrandNotificationPayload(manifest, event, details)
    let subject = msg.subject
    let payload = msg.payload
    let project = msg.project
    let author = msg.author
    let auditor = msg.auditor
    let orchestrator = msg.orchestrator
    let createdBy = msg.createdBy

    let sender = if author.len > 0: author
                 elif auditor.len > 0: auditor
                 elif getEnv("RHIZO_AGENT_NAME").len > 0: getEnv("RHIZO_AGENT_NAME")
                 else: "system:vine"

    let bodyJson = $payload
    var primaryRouted = false
    var primaryMode = ""
    var primaryTarget = ""

    # Primary routing: Dynamic Leader Discovery with Multicast Fallback
    # Step 1 (Direct Origin): Check manifest['orchestrator'] or manifest['created_by']
    var directOrigin = orchestrator
    if directOrigin.len == 0:
      directOrigin = createdBy

    if directOrigin.len > 0 and isAgentActive(directOrigin):
      primaryRouted = sendRhizoDirect(directOrigin, subject, bodyJson, project, sender)
      primaryMode = "orchestrator_direct"
      primaryTarget = directOrigin
    else:
      # Step 2 (Elected Leader): Query rhizo leader status orchestrator:<project>
      let electedLeader = queryElectedLeader(project)
      if electedLeader.len > 0 and isAgentActive(electedLeader):
        primaryRouted = sendRhizoDirect(electedLeader, subject, bodyJson, project, sender)
        primaryMode = "elected_leader"
        primaryTarget = electedLeader
      else:
        # Step 3 (Multicast Fallback): Multicast to @<project>
        primaryRouted = sendRhizoMulticast(project, subject, bodyJson, sender)
        primaryMode = "multicast_fallback"
        primaryTarget = "@" & project

    res["dispatched"] = %primaryRouted
    res["primary_mode"] = %primaryMode
    res["primary_target"] = %primaryTarget
    res["subject"] = %subject

    # Secondary Direct Notifications
    var secondaries: seq[string] = @[]
    let targetLower = primaryTarget.toLowerAscii
    let orchLower = orchestrator.toLowerAscii
    case event
    of "STRAND_SUBMITTED":
      if primaryMode != "multicast_fallback":
        let authorLower = author.toLowerAscii
        for aud in queryActiveProjectAuditors(project):
          let audLower = aud.toLowerAscii
          if audLower != authorLower and audLower != targetLower and audLower != orchLower:
            if sendRhizoDirect(aud, subject, bodyJson, project, sender):
              secondaries.add(aud)

    of "AUDIT_RATIFIED", "AUDIT_REJECTED":
      if author.len > 0 and author.toLowerAscii != auditor.toLowerAscii and
         author.toLowerAscii != targetLower and author.toLowerAscii != orchLower:
        let auditSender = if auditor.len > 0: auditor else: sender
        if sendRhizoDirect(author, subject, bodyJson, project, auditSender):
          secondaries.add(author)

    of "STRAND_WOVEN":
      if author.len > 0 and author.toLowerAscii != targetLower and author.toLowerAscii != orchLower:
        if sendRhizoDirect(author, subject, bodyJson, project, sender):
          secondaries.add(author)
      if auditor.len > 0 and auditor.toLowerAscii != author.toLowerAscii and
         auditor.toLowerAscii != targetLower and auditor.toLowerAscii != orchLower:
        if sendRhizoDirect(auditor, subject, bodyJson, project, sender):
          secondaries.add(auditor)

    res["secondary_targets"] = %secondaries
    return res

  except CatchableError as e:
    res["error"] = %e.msg
    return res

proc runRhizoListen*(author: string = "", project: string = ""): int =
  if not isRhizoAvailable():
    stderr.writeLine("[WARNING] rhizo CLI not found in PATH; cannot execute foreground listener")
    return 1
  var cmd = rhizoEnvPrefix() & "rhizo "
  if project.len > 0:
    cmd &= "--project " & quoteShell(project) & " "
  cmd &= "listen"
  if author.len > 0:
    cmd &= " " & quoteShell(author)
  return execCmd(cmd)

