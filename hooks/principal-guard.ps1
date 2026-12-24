# PreToolUse hook (ADR 0011 decision 6, fleet #39): the Principal's boundary is a hook,
# not prose. Two rule sets:
#
#   1. role principal (main session AND its sub-agents; a worker it spawns is still it):
#      - Edit/Write/NotebookEdit/MultiEdit only under: the tenant repo's docs/adr/ and
#        CONTEXT.md or GLOSSARY.md (also inside .claude/worktrees/<x>/ for a docs PR), the fleet's
#        docs/adr/ and CONTEXT.md, its own status file state/status/pe-<tenant>.md,
#        its memory and plans (~/.claude/agent-memory, ~/.claude/plans, ~/.claude/projects/<p>/memory; never the rest of
#        ~/.claude, which holds the role files and the user's settings) and the temp directory. The triage
#        ledger is NOT writable here: it is written only through node bin/triage.js,
#        whose doors check what they record (rule 2b below).
#      - Bash/PowerShell: no bare test suite (npm test / npx jest / node --test with no
#        file; test:server:all / :sweep ever), no sync-* script. One named test file passes.
#      - gh is an allowlist, closed by default and read from the tokenized words (fleet
#        #471, Get-SeatGhRefusal): reads (issue|pr view/list/status, pr diff/checks,
#        repo/release/run/workflow view/list, label list, auth status, search, a GET api
#        call, a GraphQL query), issue|pr comment, issue edit (never the wontfix or
#        duplicate label), pr create, and three api writes: POST .../issues/<n>/comments,
#        POST .../issues/<n>/dependencies/blocked_by, PATCH .../issues/comments/<id>.
#        Everything else through gh is refused: a close, a merge, a review, any other
#        api write, a GraphQL mutation.
#      - git push only to its docs/ branch, named on the command line (Get-SeatPushRefusal).
#      - No shell (bash, sh, cmd, powershell, pwsh, eval, iex, Start-Process, a sourced or
#        dot-run command): the seat fails closed, so nothing reaches gh or git through a
#        spelling the guard does not follow. gh or git push as an ARGUMENT of another
#        command is refused, as a word (find -exec gh) or inside a string (awk, sed, a
#        one-liner), in a heredoc fed to an interpreter, or inside $(...) or backticks in an
#        unquoted heredoc (Bash runs those; a quoted delimiter is text). xargs in front of gh or git is
#        refused (it appends arguments the guard cannot see). Inline node or python code
#        that names child_process or subprocess is refused. A gh api flag the guard does
#        not read is refused. The door (node <FLEET_HOME>/bin/triage.js) is exempt from
#        the net: its --premise, --edits and --question quote tickets.
#        This is a guard against the ordinary ways a session reaches for a command, not a
#        sandbox (ruling 15). Residue, as it was for the Principal: a command or an
#        argument held in a variable or a glob, an array-form spawn in a language the net
#        does not read, a script file (./x.sh, make, npm run), a git alias defined on the
#        command line.
#        In every OTHER role a command line inside another interpreter is read as units
#        of its own (best effort), so rule 2 sees a comment posted through one.
#        ACCEPTED RESIDUE: a script file the seat runs with node, a body file rewritten in
#        the same call that posts it and a redirect into a product file are not read
#        here; Edit/Write are.
#      - No Supabase or Netlify-writing MCP tool.
#   1b. role arbiter (ADR 0017 as amended 2026-12-23, fleet #471: the one triage seat, the
#      Principal retired): rule set 1 as it stands, with its own status file
#      state/status/ar-<tenant>.md. It posts proposals and Rulings and finalizes by hand as
#      the Principal did. A Verdict is still never a comment by hand: rule 2 refuses one in
#      every role, and node bin/triage.js verdict records before it posts.
#   2. every fleet role: no comment whose body begins "Approved", "Re-propose" or "Veto"
#      on any issue; and, in every role, none beginning "Endorsed", "Returned",
#      "Escalated:" or "## Verdict" (the Arbiter's Verdict, ADR 0017). Until #154 the fleet's gh login was the tenant owner's (fleetIdentity ==
#      ownerLogin) and this rule alone made an Approval, and (fleet#55) a re-proposal
#      ask, Cory's; (fleet#208) a Veto, the owner's withdrawal of a Bounded-authority
#      ready (CONTEXT.md **Veto**), is his alone the same way. Since #154 the fleet
#      acts as its own login (ADR 0015) and the owner-login gate in bin/triage.js
#      does that; this rule stays as the second
#      lock (ADR 0011 amendment). The rule reads the command being invoked, not
#      prose or heredoc text that quotes one, and a body it cannot inspect (stdin,
#      --body-file -) is refused on its own terms with the fix named (fleet #70).
#      (fleet#229) It reads every spelling gh accepts, with the tool's own quoting (a
#      tokenizer, not a regex): -b/--body/--body=V/-b=V/-bV, --body-file/-F and their =
#      forms, gh api -f/-F/--field/--raw-field body=V and body=@file, quote pieces that
#      concatenate, gh.exe or a path, and a timeout/env/nice/time/xargs/winpty/command/
#      exec/nohup wrapper (env -S included); a call inside $( ), "$( )", ( ), { } (a
#      script block, a loop body, a Bash function), backticks or after a `$x =`
#      assignment is still read. A Bash body word with an unquoted brace list, glob or
#      leading ~ is refused (the shell would rewrite it).
#      Refused as uninspectable, never cleared: a body built by a command substitution,
#      a variable or expression, or a PowerShell splat or --% list; --input; a gh api
#      graphql mutation that adds or edits a comment, or a query it cannot read; a body
#      field on an api call whose endpoint it cannot read; a body file it cannot open
#      (/tmp/x and /c/x are tried as %TEMP% and c:/ on the Bash tool).
#      It reads tool_input.command of Bash/PowerShell only: a GitHub MCP tool is outside
#      it until one is configured (none is on this host), which must arrive with a
#      rule-set-2 extension. Named residue, not seen by a rule that reads the command
#      line: a nested interpreter (sh -c, bash -c, pwsh -c, powershell -Command, cmd //c,
#      iex, Start-Process), a gh alias (gh alias set ... then the alias), a pull-request
#      review or gh pr review -c / pulls/N/reviews
#      (triage reads issue comments only), and a command longer than the hook's 15 s
#      budget can tokenize (about 100 KB takes 2.5 s). This file stays pure ASCII: a
#      BOM-less script is read in the ANSI code page by Windows PowerShell 5.1.
#   2b. every fleet role (spec fleet #193, ruling on the QA of #209 to #211): the
#      Bounded-authority flags are Cory's to create and remove, and the triage ledger is
#      written by bin/triage.js, whose checks are the point. Edit/Write/NotebookEdit/
#      MultiEdit on any path under state/flags/ or state/triage/ is refused, and so is a
#      Bash/PowerShell unit (cut at newline, ; & && ||; a pipeline is one unit) that
#      names state/flags, state/triage, a wildcard component after state/ or a bounded-a*
#      glob is refused unless it is plain: no ( ) { } or backtick (no subexpression, no
#      script block, no interpreter body), no redirect into the name, and every pipeline
#      stage's command word is read-only (cat, ls, dir, type, head, tail, Get-Content,
#      Get-ChildItem, Test-Path, Get-Item, grep, wc, cut, findstr, Select-Object,
#      Where-Object, Sort-Object, Measure-Object, Select-String). sort, uniq and rg are
#      not on the list: they can write (sort -o, uniq in out, rg --pre). git clean/
#      checkout/restore/reset/rm/mv/stash on state/, and cd/Push-Location into state in a
#      call that also names flags or triage, are refused. node passes only as node
#      <FLEET_HOME>/bin/triage.js, the script resolved against cwd. A heredoc fed to an
#      interpreter (bash, sh, node, python, powershell, pwsh, cmd) is scanned as commands;
#      any other heredoc is stripped. Quotes are dropped and path separators collapsed
#      before matching. Over-refusal is accepted; the refusal names the cause. node
#      bin/triage.js bounded-scan (and the daily summary) never name the flag or the
#      ledger path in their command line, so the scan's own write is unaffected.
#      ACCEPTED RESIDUE: a path built by string concatenation, a variable (X=state; rm
#      $X/flags) or a script written to a file and run cannot be seen by a rule that reads
#      the command line; Edit/Write, the ledger's door checks and Cory's daily summary
#      are the rest.
#
# Rollback: state/flags/principal-guard-off. Output contract: a deny is JSON on stdout
# with permissionDecision "deny"; anything else is silence + exit 0. Never exit nonzero.
$ErrorActionPreference = 'SilentlyContinue'
# The payload is UTF-8 JSON: decode it as such (the console code page would turn a U+FEFF into
# three garbage characters before the body regexes below ever saw it).
try { $raw = (New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding $false))).ReadToEnd() } catch { $raw = [Console]::In.ReadToEnd() }
$inp = $null
try { $inp = "$raw" | ConvertFrom-Json } catch {}
if (-not $inp) { exit 0 }
$home_ = $env:FLEET_HOME; $role = $env:FLEET_ROLE; $tenant = $env:FLEET_TENANT
if (-not $home_ -or -not $role) { exit 0 }                                   # not a fleet session
if (Test-Path "$home_\state\flags\principal-guard-off") { exit 0 }

$tool = "$($inp.tool_name)"
$reason = $null
$cite = "(ADR 0011; rollback flag state/flags/principal-guard-off)"
# The triage seat (rule set 1): the Arbiter since fleet #471; the retired Principal role keeps the same rules.
$seatRole = $role -in @('principal', 'arbiter')
$seat = if ($role -eq 'arbiter') { 'the Arbiter' } else { 'the Principal' }

function Normalize-Path {
  param([string]$Path, [string]$Cwd)
  if (-not $Path) { return '' }
  $p = $Path
  if ($p -match '^\\\\\?\\') { $p = $p.Substring(4) }
  if ($p -match '^\\\\(?:localhost|127\.0\.0\.1)\\([A-Za-z])\$\\') { $p = $Matches[1] + ':\' + $p.Substring($Matches[0].Length) }
  if ($p -match '^~[\\/]') { $p = $env:USERPROFILE + $p.Substring(1) }
  if (-not [IO.Path]::IsPathRooted($p) -and $Cwd) { $p = Join-Path $Cwd $p }
  try { $p = [IO.Path]::GetFullPath($p) } catch {}
  return ($p -replace '\\', '/').ToLowerInvariant().TrimEnd('/')
}
function Escape-Rx { param([string]$Text) [regex]::Escape($Text) }

# One template for every body this guard cannot read (fleet#70 stdin, fleet#229 the rest): it names the
# cause and the one-step fix instead of asserting a first word the guard never saw.
function Get-UninspectableReason {
  param([string]$Cause)
  return "the comment body is $Cause, which this guard cannot inspect, so it cannot clear the comment: no fleet session may post an issue or PR comment beginning 'Approved' (the tenant owner's Approval of a Triage proposal, CONTEXT.md **Approval**), 'Re-propose' or 'Veto' (the tenant owner's withdrawal of a Bounded-authority ready, CONTEXT.md **Veto**), and none beginning 'Endorsed', 'Returned', 'Escalated:' or '## Verdict' (CONTEXT.md **Verdict**, ADR 0017; the Arbiter's own goes through node bin/triage.js verdict): those shapes are the owner's or the door's alone, bin/triage.js recognises them by shape and author, and this guard is the second lock. Write the body to a file (in a separate call) and pass --body-file <path>; the guard reads the file's first line $cite"
}
function Get-WordCause {
  param($Word)
  if ($Word.Text -match '^@\w+$') { return 'a splat' }
  if ($Word.Text -match '\$\(|`|^[<>]\($') { return 'built by a command substitution or subshell' }
  return 'a shell variable or expression'
}
# A PowerShell backtick escape inside "..." or bare: `n `t `r `0 `a `b `f `v are control characters, any other is itself.
function Get-PsEscape {
  param([string]$Char)
  switch -CaseSensitive ($Char) {
    'n' { return "`n" }
    't' { return "`t" }
    'r' { return "`r" }
    '0' { return "`0" }
    'a' { return "`a" }
    'b' { return "`b" }
    'f' { return "`f" }
    'v' { return "`v" }
    default { return $Char }
  }
}
# A path the guard is asked to open. The Bash tool writes /tmp/x and /c/Users/x; on this host those are
# %TEMP%\x and c:/Users/x, so they are tried as well as the spelling as written.
function Read-GuardFile {
  param([string]$Val, $Word, [string]$Tool, [string]$Cwd)
  $pre = $Word.Text.Length - $Val.Length
  $altVal = $Val
  if ($pre -ge 0 -and $Word.Alt.Length -ge $pre) { $altVal = $Word.Alt.Substring($pre) }
  $cands = @($Val, $altVal)
  if ($Tool -eq 'Bash') {
    foreach ($v in @($Val, $altVal)) {
      if ($v -match '^/tmp(?:/(.*))?$') { $cands += (Join-Path ([IO.Path]::GetTempPath()) "$($Matches[1])") }
      elseif ($v -match '^/([A-Za-z])(?:/(.*))?$') { $cands += ($Matches[1] + ':/' + $Matches[2]) }
    }
  }
  foreach ($cand in $cands) {
    $fp = Normalize-Path $cand $Cwd
    if ($fp -and (Test-Path -LiteralPath $fp -PathType Leaf)) {
      try { $raw = Get-Content -LiteralPath $fp -Raw -Encoding UTF8; return [pscustomobject]@{ Opened = $true; Text = "$raw"; Shown = $altVal } } catch {}
    }
  }
  return [pscustomobject]@{ Opened = $false; Text = ''; Shown = $altVal }
}

# Quote-aware tokenizer (fleet#229). Returns the call as units (cut at an unquoted newline ; && || | &,
# never at a metacharacter inside a quote), each unit a list of words { Text; Alt; Inspectable; Sentinel }.
# Bash: '..' literal, ".." with \" \\ \$ \`, \x outside quotes, adjacent pieces concatenate.
# PowerShell: '..' with '', ".." with `x and "", here-strings @'..'@ / @".."@, ` outside quotes.
# Alt is Text with an unquoted Bash backslash kept (a Windows path written C:\dir\file).
# A word is Inspectable only when every piece that is not single-quoted is free of an expansion:
# a $ followed by a name, {, (, digit or special character (or a Bash backtick) anywhere outside '..',
# and a bare @name on PowerShell (a splat). An unquoted $( ( or Bash backtick opens a nested unit
# (so `out=$(gh ...)`, `[void](gh ...)` and `x=`gh ...`` are still read as gh calls) and leaves an
# uninspectable Sentinel word in the outer unit where the expansion stood; the outer unit goes on after
# the closing ). An unquoted # at the start of a word (and PowerShell <# #>) is a comment.
function Read-ShellUnits {
  param([string]$Text, [string]$Tool)
  $ps = ($Tool -eq 'PowerShell')
  $units = New-Object System.Collections.ArrayList
  $words = New-Object System.Collections.ArrayList
  $stack = New-Object System.Collections.ArrayList
  $t = New-Object System.Text.StringBuilder
  $a = New-Object System.Text.StringBuilder
  $st = @{ has = $false; ok = $true; bare = $true; sent = ''; kind = ''; tilde = $false }
  $expRx = '^[A-Za-z0-9_{(@*#?!$-]$'
  $ghRx = '^\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:[^\s"''`|;&()]*[\\/])?gh(?:\.exe)?(?=\s|$)'
  $extra = New-Object System.Collections.ArrayList
  $endWord = {
    if ($st.has) {
      $tx = $t.ToString()
      if ($ps -and $st.bare -and $tx -match '^@\w+$') { $st.ok = $false }
      [void]$words.Add([pscustomobject]@{ Text = $tx; Alt = $a.ToString(); Inspectable = $st.ok; Sentinel = $false; Tilde = $st.tilde })
    }
    [void]$t.Clear(); [void]$a.Clear()
    $st.has = $false; $st.ok = $true; $st.bare = $true; $st.tilde = $false
  }
  $endUnit = {
    . $endWord
    if ($words.Count) { [void]$units.Add($words); $words = New-Object System.Collections.ArrayList }
  }
  $pushFrame = {
    . $endWord
    [void]$words.Add([pscustomobject]@{ Text = $st.sent; Alt = $st.sent; Inspectable = $false; Sentinel = $true })
    [void]$stack.Add([pscustomobject]@{ Words = $words; Kind = $st.kind })
    $words = New-Object System.Collections.ArrayList
  }
  $popFrame = {
    . $endUnit
    if ($stack.Count) { $top = $stack[$stack.Count - 1]; $stack.RemoveAt($stack.Count - 1); $words = $top.Words }
  }
  $n = $Text.Length
  $i = 0
  while ($i -lt $n) {
    $c = [string]$Text[$i]
    if ($c -eq '@' -and ($i + 2) -lt $n -and ($Text[$i + 1] -eq [char]39 -or $Text[$i + 1] -eq [char]34)) {
      $m = [regex]::Match($Text.Substring($i), '^@([''"])\r?\n([\s\S]*?)\r?\n\1@')
      if ($m.Success) {
        $hb = $m.Groups[2].Value
        [void]$t.Append($hb); [void]$a.Append($hb)
        $st.has = $true; $st.bare = $false
        if ($m.Groups[1].Value -eq '"' -and $hb -match '\$[A-Za-z0-9_{(@*#?!$-]|`') { $st.ok = $false }
        $i += $m.Length
        continue
      }
    }
    if ($c -eq ' ' -or $c -eq "`t" -or $c -eq "`r") { . $endWord; $i++ }
    elseif ($c -eq "`n" -or $c -eq ';') { . $endUnit; $i++ }
    elseif ($c -eq '&') { . $endUnit; if (($i + 1) -lt $n -and $Text[$i + 1] -eq [char]38) { $i += 2 } else { $i++ } }
    elseif ($c -eq '|') { . $endUnit; if (($i + 1) -lt $n -and $Text[$i + 1] -eq [char]124) { $i += 2 } else { $i++ } }
    elseif ($c -eq '#' -and -not $st.has) {
      while ($i -lt $n -and $Text[$i] -ne [char]10) { $i++ }
    }
    elseif ($c -eq '<' -and $ps -and -not $st.has -and ($i + 1) -lt $n -and $Text[$i + 1] -eq [char]35) {
      $close = $Text.IndexOf('#>', $i + 2)
      if ($close -lt 0) { $i = $n } else { $i = $close + 2 }
    }
    elseif ($c -eq '{' -and -not $st.has -and ($ps -or ($i + 1) -ge $n -or [char]::IsWhiteSpace($Text[$i + 1]))) {
      # A script block (PowerShell) or a group / function body (Bash): its commands are units of their own.
      $st.sent = '{'; $st.kind = 'brace'; . $pushFrame; $i++
    }
    elseif ($c -eq '}' -and -not $st.has) {
      if ($stack.Count -and $stack[$stack.Count - 1].Kind -eq 'brace') { . $popFrame } else { . $endUnit }
      $i++
    }
    elseif ($c -eq '(') {
      $st.sent = '('
      # Bash process substitution <( ) / >( ): the < or > is not a word of its own.
      if (-not $ps -and $st.has -and ($t.ToString() -eq '<' -or $t.ToString() -eq '>')) { $st.sent = $t.ToString() + '('; [void]$t.Clear(); [void]$a.Clear(); $st.has = $false }
      $st.kind = 'paren'; . $pushFrame; $i++
    }
    elseif ($c -eq ')') {
      if ($stack.Count -and $stack[$stack.Count - 1].Kind -eq 'paren') { . $popFrame } else { . $endUnit }
      $i++
    }
    elseif ($c -eq '`' -and -not $ps) {
      if ($stack.Count -and $stack[$stack.Count - 1].Kind -eq 'bt') { . $popFrame } else { $st.sent = '`'; $st.kind = 'bt'; . $pushFrame }
      $i++
    }
    elseif ($c -eq "'") {
      $i++
      while ($i -lt $n) {
        $d = [string]$Text[$i]
        if ($d -eq "'") {
          if ($ps -and ($i + 1) -lt $n -and $Text[$i + 1] -eq [char]39) { [void]$t.Append("'"); [void]$a.Append("'"); $i += 2; continue }
          break
        }
        [void]$t.Append($d); [void]$a.Append($d); $i++
      }
      $i++
      $st.has = $true; $st.bare = $false
    }
    elseif ($c -eq '"') {
      $i++
      while ($i -lt $n) {
        $d = [string]$Text[$i]
        if ($ps) {
          if ($d -eq '`') {
            if (($i + 1) -lt $n) { $e = Get-PsEscape ([string]$Text[$i + 1]); [void]$t.Append($e); [void]$a.Append($e) }
            $i += 2; continue
          }
          if ($d -eq '"') {
            if (($i + 1) -lt $n -and $Text[$i + 1] -eq [char]34) { [void]$t.Append('"'); [void]$a.Append('"'); $i += 2; continue }
            break
          }
        } else {
          if ($d -eq '\') {
            $nx = ''
            if (($i + 1) -lt $n) { $nx = [string]$Text[$i + 1] }
            if ($nx -ne '' -and '"\$`'.Contains($nx)) { [void]$t.Append($nx); [void]$a.Append($nx); $i += 2; continue }
            if ($nx -eq "`n") { $i += 2; continue }
            if ($nx -eq "`r" -and ($i + 2) -lt $n -and $Text[$i + 2] -eq [char]10) { $i += 3; continue }
          } elseif ($d -eq '"') { break }
          elseif ($d -eq '`') { $st.ok = $false }
        }
        if ($d -eq '$') {
          $nx = ''
          if (($i + 1) -lt $n) { $nx = [string]$Text[$i + 1] }
          if ($nx -match $expRx) { $st.ok = $false }
          # "$(gh ...)": a gh call inside a double-quoted substitution is a unit of its own (the tail after the
          # $( is over-read, which is harmless).
          if ($nx -eq '(') {
            $tail = $Text.Substring($i + 2)
            if ($tail -match $ghRx) { foreach ($su in (Read-ShellUnits $tail $Tool)) { [void]$extra.Add($su) } }
          }
        }
        [void]$t.Append($d); [void]$a.Append($d); $i++
      }
      $i++
      $st.has = $true; $st.bare = $false
    }
    elseif ($c -eq '\' -and -not $ps) {
      if (($i + 1) -lt $n) {
        $e = [string]$Text[$i + 1]
        if ($e -eq "`n") { $i += 2; continue }
        if ($e -eq "`r" -and ($i + 2) -lt $n -and $Text[$i + 2] -eq [char]10) { $i += 3; continue }
        [void]$t.Append($e)
        if ($e -match '[\s"''\\]') { [void]$a.Append($e) } else { [void]$a.Append('\' + $e) }
        $st.has = $true; $st.bare = $false
      }
      $i += 2
    }
    elseif ($c -eq '`' -and $ps) {
      if (($i + 1) -lt $n) {
        $e = [string]$Text[$i + 1]
        if ($e -eq "`n") { $i += 2; continue }
        if ($e -eq "`r") { $i += 2; if ($i -lt $n -and $Text[$i] -eq [char]10) { $i++ }; continue }
        $e = Get-PsEscape $e
        [void]$t.Append($e); [void]$a.Append($e); $st.has = $true; $st.bare = $false
      }
      $i += 2
    }
    elseif ($c -eq '$') {
      $nx = ''
      if (($i + 1) -lt $n) { $nx = [string]$Text[$i + 1] }
      if ($nx -eq '(') { $st.sent = '$('; $st.kind = 'paren'; . $pushFrame; $i += 2 }
      else {
        if ($nx -match $expRx -or (-not $ps -and ($nx -eq "'" -or $nx -eq '"'))) { $st.ok = $false }
        [void]$t.Append('$'); [void]$a.Append('$'); $st.has = $true
        $i++
      }
    }
    else {
      # Bash expands an unquoted brace list, glob or ~ before gh sees it: -b {Approved,} posts "Approved".
      if (-not $ps) {
        if ($c -eq '*' -or $c -eq '?' -or $c -eq '[' -or $c -eq '{') { $st.ok = $false }
        elseif ($c -eq '~' -and -not $st.has) { $st.tilde = $true }
      }
      [void]$t.Append($c); [void]$a.Append($c); $st.has = $true
      $i++
    }
  }
  while ($stack.Count) { . $popFrame }
  . $endUnit
  foreach ($su in $extra) { [void]$units.Add($su) }
  return , $units
}

# gh api field flags (-f -F --field --raw-field, = or attached or next word) and --input, as entries
# { Name; Value; Word; Typed; InputFlag }. Name is the part before = (null when the word has none).
function Get-ApiFields {
  param($ArgList, [int]$Start)
  $out = New-Object System.Collections.ArrayList
  for ($x = $Start; $x -lt $ArgList.Count; $x++) {
    $aw = $ArgList[$x]; $tx = $aw.Text
    if ($tx -ceq '--input' -or $tx -cmatch '^--input=') {
      [void]$out.Add([pscustomobject]@{ Name = $null; Value = ''; Word = $aw; Typed = $false; InputFlag = $true })
      continue
    }
    $typed = $false; $val = $null; $vw = $null
    if ($tx -cmatch '^(-f|-F|--raw-field|--field)$') {
      $typed = ($tx -ceq '-F' -or $tx -ceq '--field')
      if (($x + 1) -lt $ArgList.Count) { $x++; $vw = $ArgList[$x]; $val = $vw.Text }
    } elseif ($tx -cmatch '(?s)^(--raw-field|--field)=(.*)$') { $typed = ($Matches[1] -ceq '--field'); $val = $Matches[2]; $vw = $aw }
    elseif ($tx -cmatch '(?s)^(-f|-F)=?(.+)$') { $typed = ($Matches[1] -ceq '-F'); $val = $Matches[2]; $vw = $aw }
    if ($null -eq $vw) { continue }
    $name = $null; $v = $val
    if ($val -match '(?s)^([\w\[\].-]+)=(.*)$') { $name = $Matches[1]; $v = $Matches[2] }
    [void]$out.Add([pscustomobject]@{ Name = $name; Value = $v; Word = $vw; Typed = $typed; InputFlag = $false })
  }
  return , $out
}

# --- rule set 1, the gh and git half (fleet #471). The triage seat's gh calls are an allowlist, closed by
# --- default and read from the same words rule set 2 reads, so a quoted verb, a wrapper, a flag before the
# --- verb or an attached flag value changes nothing. Returns '' when the call is inside the seat's boundary,
# --- else what the call is.
function Get-SeatGhRefusal {
  param($ArgList, [int]$VerbAt)
  $sub = $ArgList[0].Text
  $verb = ''
  if ($VerbAt -lt $ArgList.Count -and $ArgList[$VerbAt].Inspectable) { $verb = $ArgList[$VerbAt].Text }
  if ($sub -cin @('search', 'browse', 'help', 'version', 'status', '--version', '--help')) { return '' }
  $reads = @{ issue = @('view', 'list', 'status'); pr = @('view', 'list', 'diff', 'checks', 'status'); repo = @('view', 'list'); label = @('list'); release = @('view', 'list'); run = @('view', 'list'); workflow = @('view', 'list'); auth = @('status') }
  if ($reads.ContainsKey($sub) -and $verb -cin $reads[$sub]) { return '' }
  if (($sub -ceq 'issue' -or $sub -ceq 'pr') -and $verb -ceq 'comment') {   # the body is rule set 2's
    foreach ($aw in $ArgList) { if ($aw.Text -cmatch '^--delete-last') { return 'deleting a comment (--delete-last)' } }
    return ''
  }
  if ($sub -ceq 'pr' -and $verb -ceq 'create') { return '' }                            # its docs PR
  if ($sub -ceq 'issue' -and $verb -ceq 'edit') {
    for ($x = $VerbAt + 1; $x -lt $ArgList.Count; $x++) {
      $tx = $ArgList[$x].Text; $vw = $null; $val = ''
      if ($tx -cmatch '^--(add|remove)-label$') { if (($x + 1) -lt $ArgList.Count) { $x++; $vw = $ArgList[$x]; $val = $vw.Text } }
      elseif ($tx -cmatch '(?s)^--(add|remove)-label=(.*)$') { $vw = $ArgList[$x]; $val = $Matches[2] }
      if ($null -eq $vw) { continue }
      if (-not $vw.Inspectable) { return 'a label this guard cannot read (a variable or a substitution; name the label)' }
      foreach ($label in ($val -split ',')) { if ($label.Trim() -match '^(wontfix|duplicate)$') { return 'the wontfix or duplicate label (a verdict)' } }
    }
    return ''
  }
  if ($sub -ceq 'api') {
    $method = ''; $hasFields = $false; $endpoint = $null
    for ($x = 1; $x -lt $ArgList.Count; $x++) {
      $aw = $ArgList[$x]; $tx = $aw.Text
      if ($tx -cmatch '^(-X|--method)$') {
        $x++
        if ($x -lt $ArgList.Count) { if (-not $ArgList[$x].Inspectable) { return 'a gh api call whose method this guard cannot read' }; $method = $ArgList[$x].Text }
        continue
      }
      if ($tx -cmatch '^(?:--method=|-X=?)(.+)$') { if (-not $aw.Inspectable) { return 'a gh api call whose method this guard cannot read' }; $method = $Matches[1]; continue }
      if ($tx -cmatch '^(-f|-F|--field|--raw-field|--input)$') { $hasFields = $true; $x++; continue }
      if ($tx -cmatch '^(-f|-F).|^(--field|--raw-field|--input)=') { $hasFields = $true; continue }
      if ($tx -cmatch '^(-H|-q|-t|-p|--header|--jq|--template|--hostname|--cache|--preview)$') { $x++; continue }
      if ($tx -cmatch '^(-H|-q|-t|-p).|^(--header|--jq|--template|--hostname|--cache|--preview)=') { continue }
      if ($tx -cmatch '^(-i|--include|--paginate|--slurp|--silent|--verbose)$') { continue }
      # Closed by default: a grouped or unknown flag (-iXDELETE, -iH <value>) would hide a method or an endpoint.
      if ($tx -match '^-') { return "a gh api flag this guard does not read ('$tx'; write each flag on its own)" }
      if ($null -eq $endpoint) { $endpoint = $aw }
    }
    if ($null -ne $endpoint -and $endpoint.Inspectable -and $endpoint.Text -ceq 'graphql') {
      $query = $null
      foreach ($f in (Get-ApiFields $ArgList 1)) {
        if ($f.InputFlag) { return 'a GraphQL call whose body this guard cannot read (--input)' }
        if ($f.Name -ceq 'query') { if ($null -ne $query) { return 'a GraphQL call with more than one query field' }; $query = $f }
      }
      if ($null -eq $query -or -not $query.Word.Inspectable) { return 'a GraphQL call whose query this guard cannot read (pass it single-quoted, with -F for its variables)' }
      $text = "$($query.Value)"
      if ($query.Typed -and $text.StartsWith('@')) {
        $qf = Read-GuardFile $text.Substring(1) $query.Word $tool "$($inp.cwd)"
        if (-not $qf.Opened) { return "a GraphQL call whose query is in a file this guard could not open ($($qf.Shown))" }
        $text = "$($qf.Text)"
      }
      if ($text -match '\bmutation\b') { return 'a GraphQL mutation' }
      return ''
    }
    $m = $method.ToUpperInvariant()
    if (-not $m) { $m = if ($hasFields) { 'POST' } else { 'GET' } }
    if ($m -ceq 'GET') { return '' }
    if ($null -eq $endpoint -or -not $endpoint.Inspectable) { return "a gh api $m call whose endpoint this guard cannot read (write the path out)" }
    $ep = (($endpoint.Text -replace '^https://api\.github\.com', '') -replace '^/+', '') -replace '\?.*$', ''
    if ($m -ceq 'POST' -and $ep -match '^repos/[^/]+/[^/]+/issues/\d+/(comments|dependencies/blocked_by)$') { return '' }
    if ($m -ceq 'PATCH' -and $ep -match '^repos/[^/]+/[^/]+/issues/comments/\d+$') { return '' }
    return "a gh api $m call to '$($endpoint.Text)'"
  }
  return "a 'gh $(("$sub $verb").Trim())' call"
}
# The seat pushes its docs/ branch and nothing else. $Words[$At] is the git command word. Returns '' unless
# the words are a push it may not make.
function Get-SeatPushRefusal {
  param($Words, [int]$At)
  $x = $At + 1
  while ($x -lt $Words.Count) {
    $tx = $Words[$x].Text
    if ($tx -cmatch '^(-C|-c|--git-dir|--work-tree|--namespace)$') { $x += 2; continue }
    if ($tx -match '^-') { $x++; continue }
    break
  }
  if ($x -ge $Words.Count -or $Words[$x].Text -cne 'push') { return '' }
  $names = @()
  for ($y = $x + 1; $y -lt $Words.Count; $y++) {
    $word = $Words[$y]; $tx = $word.Text
    if ($word.Sentinel -or $tx -match '^\d*[<>]') { break }   # a redirect ends the arguments
    if (-not $word.Inspectable) { return 'a git push with a word this guard cannot read (a variable or a substitution)' }
    if ($tx -cmatch '^(--all|--mirror|--tags|--follow-tags|--delete|-d|--prune)$') { return "git push $tx" }
    if ($tx -cmatch '^(--repo|--receive-pack|--exec|-o|--push-option|--recurse-submodules)$') { $y++; continue }
    if ($tx -match '^-') { continue }
    $names += $tx
  }
  if ($names.Count -lt 2) { return 'a git push that names no branch (git push -u origin docs/<slug>)' }
  for ($y = 1; $y -lt $names.Count; $y++) {
    $dst = $names[$y] -replace '^\+', ''
    if ($dst.Contains(':')) { $dst = $dst.Substring($dst.LastIndexOf(':') + 1) }
    if ($dst -notmatch '^(refs/heads/)?docs/[A-Za-z0-9._/-]+$') { return "a git push to '$($names[$y])', which is not a docs/ branch" }
  }
  return ''
}

# --- rule set 2: no session posts an Approval (every fleet role, sub-agents included) ---
if ($tool -in @('Bash', 'PowerShell')) {
  $cmd = "$($inp.tool_input.command)"
  # fleet#70: the rule reads the command being INVOKED, never prose that quotes one.
  # Bash heredoc bodies (a ticket written with cat, a fixture, documentation) are
  # dropped first. Then Read-ShellUnits (fleet#229, a quote-aware tokenizer for the
  # tool's own quoting) cuts the call into units on an unquoted newline ; & && | ||
  # and around ( ) $( and Bash backticks WITHOUT a metacharacter inside a quoted body
  # ever ending the body early, and reads each unit as words. Only a unit whose command
  # word is gh (after VAR=value, `$x =` and [type] prefixes and the timeout / env /
  # command / exec / nohup / time / nice / winpty / xargs wrappers, a path or .exe read
  # as gh) and whose subcommand is issue|pr comment, or api on a comments endpoint, is a
  # comment; its body and body-file arguments are read from the words in every spelling
  # gh accepts (-b, --body, --body=V, -b=V, -bV, --body-file, -F, = forms, gh api
  # -f/-F/--field/--raw-field body=V and body=@file). A `gh issue create -b "run gh
  # issue comment ..."` is not a comment, and neither is a heredoc line that says so,
  # while `-b "Approved (batch 41)"` is still the whole body it always was. A body the
  # guard cannot read (stdin, a command substitution, a variable, a splat, --input, a
  # GraphQL comment mutation or query it cannot read, a file it cannot open) is refused
  # on its own terms, never cleared.
  # The seat's text patterns (fleet #471): a gh command, a git push, code that starts another process.
  $seatGhText = '(?m)(^|[^\w.-])gh(\.exe)?["'']?\s+[A-Za-z-]'
  $seatPushText = '(?m)(^|[^\w.-])git(\.exe)?\b[^|;&\r\n]{0,80}\bpush\b'
  $seatSpawnText = 'child_process|process\.binding|process\.dlopen|subprocess|os\.system|os\.popen|os\.exec'
  # A heredoc fed to an interpreter is a script, and its body is stripped below with every other heredoc: for the seat it is
  # read here first. A heredoc written to a file or passed to gh is text and is not read (a comment body may quote a command).
  if ($seatRole) {
    foreach ($hm in [regex]::Matches($cmd, '(?m)^(?<pre>[^\r\n]*?)<<-?\s*(?<q>["'']?)(?<d>\w+)\k<q>(?<post>[^\r\n]*)\r?\n(?<body>[\s\S]*?)\r?\n[ \t]*\k<d>[ \t]*(?=\r?\n|$)')) {
      $around = $hm.Groups['pre'].Value + ' ' + $hm.Groups['post'].Value
      # An unquoted delimiter makes Bash run every $(...) and backtick in the body, whatever the heredoc is fed to.
      if (-not $hm.Groups['q'].Value) {
        foreach ($sub in [regex]::Matches($hm.Groups['body'].Value, '\$\((?<a>[^)]*)\)|`(?<b>[^`]*)`')) {
          $inner = $sub.Groups['a'].Value + $sub.Groups['b'].Value
          if ($inner -match $seatGhText -or $inner -match $seatPushText) { $reason = "a gh command or a git push inside $(...) or backticks in an unquoted heredoc is outside $seat's boundary: Bash runs it. Quote the delimiter (<<'EOF') for text, and run gh itself $cite" }
        }
      }
      # Only the command that receives the heredoc counts: the last command before the << and, when the heredoc is piped on, the
      # next stage (cat <<EOF | node -). Its first three words are looked at, so env X=1 node - is read and cat > sed.md is not.
      $receiver = @($hm.Groups['pre'].Value -split '&&|\|\||;|\|')[-1]
      $piped = if ($hm.Groups['post'].Value -match '^[^|;&]*\|\s*([^|;&]+)') { $Matches[1] } else { '' }
      $fed = $false
      foreach ($stage in @($receiver, $piped)) {
        foreach ($word in @("$stage".Trim() -split '\s+' | Select-Object -First 3)) {
          if ((($word -replace '^.*[\\/]', '') -replace '\.exe$', '') -match '^(bash|sh|zsh|dash|node|nodejs|bun|deno|python[\d.]*|py|perl|ruby|php|make|awk|sed|powershell|pwsh|cmd)$') { $fed = $true }
        }
      }
      if (-not $fed) { continue }
      $body = $hm.Groups['body'].Value
      if ($body -match $seatGhText -or $body -match $seatPushText -or $body -match $seatSpawnText) {
        $reason = "a script fed to an interpreter on a heredoc that runs gh, a git push or another process is outside $seat's boundary: this guard reads gh only as the command itself, so run the command directly $cite"
      }
    }
  }
  $stripped = [regex]::Replace($cmd, '<<-?\s*(["'']?)(\w+)\1[^\r\n]*\r?\n[\s\S]*?\r?\n[ \t]*\2[ \t]*(?=\r?\n|$)', '#heredoc-stripped')
  $units = Read-ShellUnits $stripped $tool
  $mutationRx = '\b(?:add|update)\w*Comment|addPullRequestReview'
  for ($u = 0; $u -lt $units.Count; $u++) {
    if ($reason) { break }
    $w = @($units[$u])
    $k = 0
    while ($k -lt $w.Count -and ($w[$k].Sentinel -or $w[$k].Text -match '^[{!]+$')) { $k++ }
    if ($k -ge $w.Count) { continue }
    $w[$k] = [pscustomobject]@{ Text = ($w[$k].Text -replace '^[{!]+', ''); Alt = $w[$k].Alt; Inspectable = $w[$k].Inspectable; Sentinel = $false }
    $g = -1
    $j = $k
    $viaXargs = $false
    $isDoor = $false
    while ($j -lt $w.Count) {
      $tx = $w[$j].Text
      if ($w[$j].Sentinel) { break }
      if ($tx -match '^[A-Za-z_]\w*=') { $j++; continue }
      if ($tool -eq 'PowerShell' -and $tx -match '^\$[\w:]+$' -and ($j + 1) -lt $w.Count -and $w[$j + 1].Text -match '^[+*/-]?=$') { $j += 2; continue }
      if ($tool -eq 'PowerShell' -and $tx -match '^\[[\w.,\[\]]+\]$') { $j++; continue }
      if ($tx -cmatch '^(if|then|else|elif|do|while|until)$') { $j++; continue }
      $nm = ($tx -replace '^.*[\\/]', '') -replace '\.exe$', ''
      if ($nm -eq 'timeout') {
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^-') { if ($w[$j].Text -cmatch '^(-k|-s|--kill-after|--signal)$') { $j++ }; $j++ }
        if ($j -lt $w.Count -and $w[$j].Text -match '^\d') { $j++ }
        continue
      }
      if ($nm -eq 'env') {
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^(-|[A-Za-z_]\w*=)') {
          $ot = $w[$j].Text
          if ($ot -ceq '-S' -or $ot -ceq '--split-string') {
            # env -S "gh issue comment ..." : the string is a command line of its own.
            if (($j + 1) -lt $w.Count) { foreach ($su in (Read-ShellUnits $w[$j + 1].Text $tool)) { [void]$units.Add($su) } }
            $j++
          } elseif ($ot -cmatch '^-S(.+)$') { foreach ($su in (Read-ShellUnits $Matches[1] $tool)) { [void]$units.Add($su) } }
          elseif ($ot -cmatch '^(-u|--unset|-C|--chdir)$') { $j++ }
          $j++
        }
        continue
      }
      if ($nm -eq 'nice') {
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^-') { if ($w[$j].Text -cmatch '^(-n|--adjustment)$') { $j++ }; $j++ }
        continue
      }
      if ($nm -eq 'xargs') {
        $viaXargs = $true
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^-') { if ($w[$j].Text -cmatch '^(-I|-n|-P|-L|-s|-d|-E|-a|-l|-i)$') { $j++ }; $j++ }
        continue
      }
      if ($nm -eq 'time') {
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^-') { if ($w[$j].Text -cmatch '^(-f|-o|--format|--output)$') { $j++ }; $j++ }
        continue
      }
      if ($nm -eq 'command' -or $nm -eq 'exec' -or $nm -eq 'nohup' -or $nm -eq 'winpty') {
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^-') { $j++ }
        continue
      }
      # fleet #471, rule set 1 (the triage seat; it fails closed): the seat runs no shell and no other command
      # interpreter, so nothing reaches gh or git through a spelling this guard does not follow. In a week of real
      # seat sessions the only such calls were three PowerShell sleeps. Inline node code (its JSON handling) passes
      # unless it can start a process.
      if ($seatRole) {
        if ($tx -ceq '.' -or $nm -match '^(bash|sh|zsh|dash|ksh|fish|cmd|pwsh|powershell|eval|iex|Invoke-Expression|Start-Process|saps|start|source)$') {
          $reason = "running a shell or another interpreter ($nm) is outside $seat's boundary: this guard reads the command line it is given, so run the command itself (to wait, run sleep in the background or end the turn: a worker's result wakes you) $cite"
          break
        }
        if ($viaXargs -and ($nm -eq 'gh' -or $nm -eq 'git')) {
          $reason = "xargs in front of $nm appends arguments this guard cannot read, which is outside $seat's boundary: run $nm itself with its arguments written out $cite"
          break
        }
        # The door: node <FLEET_HOME>/bin/triage.js. Its --premise, --edits and --question quote tickets, so its arguments are text.
        $isDoor = ($nm -match '^(node|nodejs)$') -and (($j + 1) -lt $w.Count) -and ((Normalize-Path $w[$j + 1].Text "$($inp.cwd)") -eq (Normalize-Path "$home_/bin/triage.js" ''))
        # Only when every argument is readable: in a double-quoted --premise Bash runs backticks and $(...), so such a call is read by the net.
        if ($isDoor -and @($w[($j + 1)..($w.Count - 1)] | Where-Object { -not $_.Inspectable }).Count -gt 0) { $isDoor = $false }
        if ($isDoor) { break }
        if ($nm -match '^(node|nodejs|bun|deno|python[\d.]*|py)$') {
          for ($q = $j + 1; $q -lt $w.Count; $q++) {
            if ($w[$q].Text -match $seatSpawnText) { $reason = "inline code that can start another process (child_process, subprocess) is outside $seat's boundary: run the command itself $cite" }
          }
          # no break: the net below still reads the code's text
        }
        if ($nm -eq 'git') {
          $pushWhy = Get-SeatPushRefusal $w $j
          if ($pushWhy) { $reason = "$pushWhy is outside $seat's boundary: it pushes its docs/ branch and nothing else (git push -u origin docs/<slug>), and opens docs PRs only $cite" }
          break
        }
      }
      # Every other role: a command line carried inside another interpreter (bash -lc "...", powershell -Command "...",
      # cmd /c "...", eval "...", iex "...") is read as units of its own, as env -S is, so rule set 2 sees a comment
      # posted through one. Best effort: a spelling this does not follow is left to the other rules, as before #471.
      $nested = $null; $nestedTool = $tool; $nestedHit = $false
      if ($nm -match '^(bash|sh|zsh|dash)$') {
        $nestedHit = $true; $nestedTool = 'Bash'
        for ($q = $j + 1; $q -lt $w.Count; $q++) {
          if ($w[$q].Text -cmatch '^-[A-Za-z]*c[A-Za-z]*$') { if (($q + 1) -lt $w.Count) { $nested = @($w[$q + 1]) }; break }
          if ($w[$q].Text -notmatch '^-') { break }
        }
      } elseif ($nm -match '^(pwsh|powershell)$') {
        $nestedHit = $true; $nestedTool = 'PowerShell'
        for ($q = $j + 1; $q -lt $w.Count; $q++) {
          $ot = $w[$q].Text
          if ($ot -match '^-(e|ec|en\w*)$') { break }                                                                     # -EncodedCommand: unreadable
          if ($ot -match '^-(f|fi|fil|file)$') { break }                                                                  # a script file
          if ($ot -match '^-(ex\w*|ep|w\w*|o\w*|i\w*|config\w*|v\w*|psc\w*|settings\w*|custom\w*)$') { $q++; continue }   # options that take a value
          if ($ot -match '^-(c|co\w*)$') { $q++ } elseif ($ot -match '^-') { continue }                                   # -Command, else a switch
          if ($q -lt $w.Count) { $nested = @($w[$q..($w.Count - 1)]) }                                                    # the command line (also the positional form)
          break
        }
      } elseif ($nm -match '^(eval|iex|Invoke-Expression)$') {
        $nestedHit = $true
        if (($j + 1) -lt $w.Count) { $nested = @($w[($j + 1)..($w.Count - 1)]) }
      } elseif ($nm -eq 'cmd') {
        $j++
        while ($j -lt $w.Count -and $w[$j].Text -match '^/{1,2}[A-Za-z]$') { $j++ }
        if ($j -lt $w.Count -and $w[$j].Text -match '\s') { $nestedHit = $true; $nestedTool = 'Bash'; $nested = @($w[$j]) } else { continue }   # cmd /c gh ...: the words that follow are the command
      }
      if ($nestedHit) {
        if ($null -ne $nested -and @($nested | Where-Object { -not $_.Inspectable }).Count -eq 0) {
          foreach ($su in (Read-ShellUnits ((@($nested | ForEach-Object { $_.Text })) -join ' ') $nestedTool)) { [void]$units.Add($su) }
        }
        break
      }
      if ($nm -eq 'gh') { $g = $j }
      break
    }
    if ($g -lt 0) {
      # The seat's net (it fails closed on the text, as the flat rules it replaced did): gh, or git push, as an
      # ARGUMENT of some other command is refused, whether it is a word of its own (find -exec gh, stdbuf gh, a
      # wrapper this loop does not know) or sits inside a string (awk 'system("gh ...")', sed's e, a one-liner).
      # The allowlist above reads gh only as the command. gh's own arguments are not read here, so a comment body
      # may quote a command; nor is the command word's own text (a PowerShell here-string piped to a file is a body).
      # Over-refusal is accepted: echo "run gh issue view" is refused too.
      if ($seatRole -and -not $reason -and -not $isDoor) {
        $sawGit = $false
        for ($q = $k; $q -lt $w.Count; $q++) {
          $wt = $w[$q].Text
          $an = ($wt -replace '^.*[\\/]', '') -replace '\.exe$', ''
          if ($q -ne $j -and ($an -eq 'gh' -or $wt -match $seatGhText)) { $reason = "a gh command passed as an argument of another command is outside $seat's boundary: this guard reads gh only as the command itself, so run gh directly (text for a comment goes in a file, written with the Write tool and passed with --body-file) $cite"; break }
          # A shell named as an argument counts only with its command flag after it (find -exec bash -c ...): grep "powershell" file is a search.
          $shellRuns = $false
          if ($q -ne $j -and $an -match '^(bash|sh|zsh|dash|ksh|cmd|pwsh|powershell)$') { for ($s = $q + 1; $s -lt $w.Count -and $s -le $q + 6; $s++) { if ($w[$s].Text -cmatch '^(-[A-Za-z]*c[A-Za-z]*|-[Cc]ommand|-[Ee]ncodedCommand|/{1,2}[ckCK])$') { $shellRuns = $true } } }
          if ($shellRuns) { $reason = "a shell ($an) passed as an argument of another command is outside $seat's boundary: run the command itself $cite"; break }
          if ($q -ne $j -and $an -eq 'git') { $sawGit = $true }
          if ($q -ne $j -and (($sawGit -and $an -eq 'push') -or $wt -match $seatPushText)) { $reason = "git push passed as an argument of another command is outside $seat's boundary: run git push itself, to a docs/ branch $cite"; break }
        }
      }
      continue
    }
    $args_ = @()
    if (($g + 1) -lt $w.Count) { $args_ = @($w[($g + 1)..($w.Count - 1)]) }
    # gh accepts -R/--repo before the subcommand too (gh -R o/r issue comment ...): read past it, in every role (fleet #471).
    while ($args_.Count -gt 0 -and $args_[0].Text -cmatch '^(-R|--repo)') {
      $skip = if ($args_[0].Text -cmatch '^(-R|--repo)$') { 2 } else { 1 }
      $args_ = if ($args_.Count -gt $skip) { @($args_[$skip..($args_.Count - 1)]) } else { @() }
    }
    if ($args_.Count -eq 0) { continue }
    if ($tool -eq 'PowerShell') {
      foreach ($aw in $args_) { if ($aw.Text -ceq '--%') { $reason = Get-UninspectableReason 'a PowerShell stop-parsing (--%) argument list'; break } }
      if ($reason) { break }
    }
    if (-not $args_[0].Inspectable) { $reason = Get-UninspectableReason (Get-WordCause $args_[0]); break }
    $sub = $args_[0].Text
    # gh accepts -R/--repo between a subcommand and its verb: the verb is the first word after them (fleet #471).
    $vi = 1
    while ($vi -lt $args_.Count) {
      if ($args_[$vi].Text -cmatch '^(-R|--repo)$') { $vi += 2; continue }
      if ($args_[$vi].Text -cmatch '^(--repo=|-R.)') { $vi++; continue }
      break
    }
    # Rule set 1, the gh half: applied here because this loop already resolved gh.exe paths, wrappers and quoting.
    if ($seatRole) {
      $seatWhy = Get-SeatGhRefusal $args_ $vi
      if ($seatWhy) {
        $reason = "$seatWhy is outside $seat's boundary: through gh it reads (view, list, diff, checks, a GET api call, a GraphQL query), comments (gh issue comment, gh pr comment), edits an issue's body, labels and blocked-by edge (gh issue edit) and opens its docs PR (gh pr create); closing, merging, wontfix and duplicate are Cory's, and a Verdict goes through node bin/triage.js verdict $cite"
        break
      }
    }
    $kind = ''
    $ai = 1
    $epUnins = $null
    if ($sub -eq 'issue' -or $sub -eq 'pr') {
      if ($args_.Count -gt $vi -and -not $args_[$vi].Inspectable) { $reason = Get-UninspectableReason (Get-WordCause $args_[$vi]); break }
      if ($args_.Count -gt $vi -and $args_[$vi].Text -eq 'comment') { $kind = 'cmt'; $ai = $vi + 1 }
    } elseif ($sub -eq 'api') {
      $graphql = $false; $endpoint = $false; $epWord = $null; $epSeen = $false
      $valueFlags = '^(-f|-F|-H|-X|-q|-t|-p|--field|--raw-field|--header|--method|--jq|--template|--hostname|--cache|--preview|--input)$'
      for ($x = 1; $x -lt $args_.Count; $x++) {
        $tx = $args_[$x].Text
        if ($tx -cmatch $valueFlags) { $x++; continue }
        if ($tx -match '^-') { continue }
        if ($tx -ceq 'graphql') { $graphql = $true; $epSeen = $true; continue }
        if (-not $epSeen) { $epSeen = $true; $epWord = $args_[$x] }
        if ($tx -notmatch '^\w+=' -and $tx -notmatch '\s' -and $tx -match '\bcomments\b') { $endpoint = $true }
      }
      $fields = Get-ApiFields $args_ 1
      if ($graphql) {
        # Only a mutation that adds or edits a comment is a comment; addSubIssue and the like pass.
        foreach ($aw in $args_) { if ($aw.Text -match $mutationRx) { $reason = Get-UninspectableReason 'a GraphQL mutation'; break } }
        if (-not $reason) {
          foreach ($f in $fields) {
            if ($f.InputFlag) { $reason = Get-UninspectableReason 'a JSON body passed through --input'; break }
            if ($f.Name -ceq 'query') {
              if (-not $f.Word.Inspectable) { $reason = Get-UninspectableReason 'a GraphQL query this guard cannot read'; break }
              if ($f.Typed -and $f.Value.StartsWith('@')) {
                $qf = Read-GuardFile $f.Value.Substring(1) $f.Word $tool "$($inp.cwd)"
                if (-not $qf.Opened) { $reason = Get-UninspectableReason "in a file this guard could not open ($($qf.Shown))"; break }
                if ($qf.Text -match $mutationRx) { $reason = Get-UninspectableReason 'a GraphQL mutation'; break }
              }
            }
          }
        }
        continue
      }
      if ($endpoint -or ($null -ne $epWord -and -not $epWord.Inspectable)) { $kind = 'api' }
      if ($null -ne $epWord -and -not $epWord.Inspectable) { $epUnins = $epWord }
    }
    if (-not $kind) { continue }
    for ($x = $ai; $x -lt $args_.Count; $x++) { if (-not $args_[$x].Inspectable -and $args_[$x].Text -match '^@\w+$') { $reason = Get-UninspectableReason 'a splat'; break } }
    if ($reason) { break }
    # Arg walk: each hit is a literal body or a body file, with the word that carries it.
    # A flag spelled inside a quoted body is that body's text: the value word is consumed whole.
    $bodies = @()
    $hits = @()
    if ($kind -eq 'cmt') {
      for ($x = $ai; $x -lt $args_.Count; $x++) {
        $aw = $args_[$x]; $tx = $aw.Text
        $val = $null; $valWord = $null; $isFile = $false
        if ($tx -ceq '-b' -or $tx -ceq '--body' -or $tx -ceq '-F' -or $tx -ceq '--body-file') {
          $isFile = ($tx -ceq '-F' -or $tx -ceq '--body-file')
          if (($x + 1) -lt $args_.Count) { $x++; $valWord = $args_[$x]; $val = $valWord.Text }
        } elseif ($tx -cmatch '(?s)^--body=(.*)$') { $val = $Matches[1]; $valWord = $aw }
        elseif ($tx -cmatch '(?s)^--body-file=(.*)$') { $val = $Matches[1]; $valWord = $aw; $isFile = $true }
        elseif ($tx -cmatch '(?s)^-b=?(.+)$') { $val = $Matches[1]; $valWord = $aw }
        elseif ($tx -cmatch '(?s)^-F=?(.+)$') { $val = $Matches[1]; $valWord = $aw; $isFile = $true }
        if ($null -ne $valWord) { $hits += , @($val, $valWord, $isFile) }
      }
    } else {
      foreach ($f in $fields) {
        if ($f.InputFlag) { $reason = Get-UninspectableReason 'a JSON body passed through --input'; break }
        if ($f.Name -ceq 'body') {
          if ($f.Typed -and $f.Value.StartsWith('@')) { $hits += , @($f.Value.Substring(1), $f.Word, $true) } else { $hits += , @($f.Value, $f.Word, $false) }
        } elseif (-not $f.Word.Inspectable -and $null -eq $f.Name) {
          $reason = Get-UninspectableReason (Get-WordCause $f.Word); break
        }
      }
      # A body field on a call whose endpoint the guard cannot read may be a comment's.
      if (-not $reason -and $hits.Count -gt 0 -and $null -ne $epUnins) { $reason = Get-UninspectableReason (Get-WordCause $epUnins) }
    }
    if ($reason) { break }
    foreach ($hit in $hits) {
      $val = $hit[0]; $valWord = $hit[1]
      if (-not $valWord.Inspectable) { $reason = Get-UninspectableReason (Get-WordCause $valWord); break }
      if (-not $hit[2]) {
        if ($valWord.Tilde) { $reason = Get-UninspectableReason 'a shell variable or expression'; break }
        $bodies += $val; continue
      }
      if ($val -eq '-') { $reason = Get-UninspectableReason 'passed on stdin (--body-file - / -F - / body=@-)'; break }
      $bf = Read-GuardFile $val $valWord $tool "$($inp.cwd)"
      if (-not $bf.Opened) { $reason = Get-UninspectableReason "in a file this guard could not open ($($bf.Shown))"; break }
      $bodies += ($bf.Text -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
    }
    if ($reason) { break }
    foreach ($body in $bodies) {
      # \uFEFF: JS \s admits a BOM and .NET \s does not, so the two locks must agree. The escape is a
      # regex escape on purpose: this file is BOM-less ASCII and Windows PowerShell 5.1 reads it in the
      # ANSI code page, so a literal U+FEFF here would become three other characters.
      if ("$body" -match '^(?:\s|\uFEFF|\\n)*approved\b') {
        $reason = "a comment that begins 'Approved' is the tenant owner's Approval of a Triage proposal (CONTEXT.md **Approval**) and no fleet session may post one under any role: an Approval is the owner's alone, bin/triage.js recognises it by shape and author, and this guard is the second lock. Say what you mean in other words ('the lead agrees', 'ruled: ...') or leave the decision to Cory $cite"
        break
      }
      if ("$body" -match '^(?:\s|\uFEFF|\\n)*re-?propose\b') {
        $reason = "a comment that begins 'Re-propose' is the tenant owner's ask for a new Triage proposal and no fleet session may post one under any role (fleet#55): a re-proposal ask is the owner's alone, bin/triage.js recognises it by shape and author, and this guard is the second lock. Say what you mean in other words ('the scope changed; the Arbiter should look again') or leave the ask to Cory $cite"
        break
      }
      # fleet#208: matched exactly like Approved (case-insensitive, leading whitespace or a literal \n skipped, first word only).
      if ("$body" -match '^(?:\s|\uFEFF|\\n)*veto\b') {
        $reason = "a comment that begins 'Veto' is the tenant owner's withdrawal of a Bounded-authority ready (CONTEXT.md **Veto**) and no fleet session may post one under any role: a Veto is the owner's alone, bin/triage.js recognises it by shape and author, and this guard is the second lock. Say what you mean in other words ('the lead is holding this ticket', 'this ready is wrong because ...') or leave the Veto to Cory $cite"
        break
      }
      # ADR 0017: a Verdict is the Arbiter's alone and goes through the door, never a comment by hand, in every role (fleet #471). Matched like Approved (first word, or a '## Verdict' heading).
      if ("$body" -match '^(?:\s|\uFEFF|\\n)*(?:endorsed\b|returned\b|escalated\s*:|##\s*verdict\b)') {
        $reason = "a comment that begins 'Endorsed', 'Returned', 'Escalated:' or '## Verdict' is the Arbiter's Verdict on a Triage proposal (CONTEXT.md **Verdict**, ADR 0017) and no fleet session posts one by hand, the Arbiter included (its Verdict goes through 'node bin/triage.js verdict'): an Endorsement is a Ruling, bin/triage.js recognises it by shape and author, and this guard is the second lock. Say what you mean in other words ('the lead agrees with the proposal', 'sent back to the IC') or leave the decision to the Arbiter $cite"
        break
      }
    }
  }
}

# --- rule 2b: the Bounded-authority flags and the triage ledger (every fleet role) ---
$flagsCause = "the Bounded-authority flags (state/flags/bounded-authority-*) are Cory's to create and remove, and the triage ledger (state/triage/) is written by node bin/triage.js, whose doors check what they record; say what you found in your status file instead $cite"
if (-not $reason -and $tool -in @('Edit', 'Write', 'NotebookEdit', 'MultiEdit')) {
  $t2 = "$($inp.tool_input.file_path)"; if (-not $t2) { $t2 = "$($inp.tool_input.notebook_path)" }
  $t2N = Normalize-Path $t2 "$($inp.cwd)"
  $homeN2 = Normalize-Path $home_ ''
  if ($t2N -match "^$(Escape-Rx $homeN2)/state/(flags|triage)[. ]*(:[^/]*)?(/|$)") { $reason = $flagsCause }
}
if (-not $reason -and $tool -in @('Bash', 'PowerShell')) {
  $cmd2 = "$($inp.tool_input.command)"
  # A heredoc fed to an interpreter is a script: its body is scanned as commands. Any other
  # heredoc (a ticket or a note written with cat) is text and is stripped.
  $scan = [regex]::Replace($cmd2, '(?m)^(?<pre>[^\r\n]*?)<<-?\s*(?<q>["'']?)(?<d>\w+)\k<q>(?<post>[^\r\n]*)\r?\n(?<body>[\s\S]*?)\r?\n[ \t]*\k<d>[ \t]*(?=\r?\n|$)',
    [System.Text.RegularExpressions.MatchEvaluator]{
      param($m)
      if ($m.Groups['pre'].Value -match '(?<![\w.-])(?:bash|sh|zsh|dash|node|nodejs|python\d*|powershell|pwsh|cmd)(?:\.exe)?(?![\w-])') { return $m.Groups['pre'].Value + ' ' + $m.Groups['post'].Value + "`n" + $m.Groups['body'].Value }
      return $m.Groups['pre'].Value + ' ' + $m.Groups['post'].Value + '#heredoc-stripped'
    })
  # Quotes are dropped and every run of separators (and ./ segments) becomes one /, so that
  # state//flags, state/./flags, state\flags, state/"flags" and 'state'/flags all read alike.
  $norm = (($scan -replace '\\\\\?\\', '') -replace '["'']', '') -replace '[\\/]+(\.[\\/]+)*', '/'
  $stateRx = '(?<![\w-])state/(?:flags|triage)(?![\w.-])|(?<![\w-])state/[^\s/]*[*?\[]|(?<![\w-])bounded-(?:authority-|a[\w-]*[*?\[])'
  $readOnlyWords = @('cat', 'ls', 'dir', 'type', 'head', 'tail', 'Get-Content', 'Get-ChildItem', 'Test-Path', 'Get-Item',
    'grep', 'wc', 'cut', 'findstr', 'Select-Object', 'Where-Object', 'Sort-Object', 'Measure-Object', 'Select-String')
  # cd/Push-Location into state, in a call that also names flags or triage: the relative rm that follows is unseen.
  if (($norm -match '(?:^|[\s;&|(])(?:cd|chdir|pushd|Push-Location|Set-Location|sl)\s+\S*(?<![\w-])state/?(?=\s|;|&|\||$)') -and ($norm -match '(?<![\w-])(?:flags|triage)(?![\w-])')) { $reason = $flagsCause }
  if (-not $reason) {
    $pinned = Normalize-Path "$home_/bin/triage.js" ''
    foreach ($unit in [regex]::Split($norm, '\r?\n|;|&&|\|\||&')) {
      $git = ($unit -match 'git(?:\s+-[Cc]\s+\S+|\s+--?\S+)*\s+(?:clean|checkout|restore|reset|rm|mv|stash)\b') -and ($unit -match '(?<![\w-])state(?:/|\s|$)')
      if (-not ($git -or ($unit -match $stateRx))) { continue }
      # Plain or refused: a subexpression, a script block or a backtick makes the unit something this rule cannot read.
      $bad = $git -or ($unit -match '[(){}`]') -or ($unit -match ('>\s*\S*(?:' + $stateRx + ')'))
      if (-not $bad) {
        foreach ($stage in ($unit -split '\|')) {
          if ($stage -match '^\s*$') { continue }
          $word = ''
          if ($stage -match '^\s*(?:\w+=\S*\s+)*(?<w>\S+)') { $word = ([IO.Path]::GetFileName("$($Matches['w'])")) -replace '\.exe$', '' }
          if ($word -eq 'node') {
            $script = ''
            if ($stage -match '^\s*\S+\s+(?<s>\S+)') { $script = $Matches['s'] }
            if ((Normalize-Path $script "$($inp.cwd)") -ne $pinned) { $bad = $true; break }
            continue
          }
          if ($readOnlyWords -notcontains $word) { $bad = $true; break }
        }
      }
      if ($bad) { $reason = $flagsCause; break }
    }
  }
}

# --- rule set 1: the triage seat's write and action boundary. The Arbiter since fleet #471 (one-pass triage);
# --- the retired Principal role keeps the same rules.
if (-not $reason -and $role -in @('principal', 'arbiter')) {
  $seat = if ($role -eq 'arbiter') { 'the Arbiter' } else { 'the Principal' }
  $statusPrefix = if ($role -eq 'arbiter') { 'ar' } else { 'pe' }
  $repo = ''
  try { if ($tenant) { $repo = (Get-Content "$home_\tenants\$tenant.json" -Raw -Encoding UTF8 | ConvertFrom-Json).repo } } catch {}
  $repoN = Normalize-Path $repo ''
  $homeN = Normalize-Path $home_ ''
  $profileN = Normalize-Path $env:USERPROFILE ''
  $tempN = Normalize-Path ([IO.Path]::GetTempPath()) ''
  # Inside the tenant repo or the fleet only the named files are writable; the
  # memory and temp allowances apply only OUTSIDE both (a repo that happens to live
  # under the temp directory, as the test fixture does, gets no blanket pass).
  $insideRules = @()
  if ($repoN) {
    $insideRules += "^$(Escape-Rx $repoN)/(\.claude/worktrees/[^/]+/)?docs/adr/[^/]+\.md$"
    $insideRules += "^$(Escape-Rx $repoN)/(\.claude/worktrees/[^/]+/)?context\.md$"
    $insideRules += "^$(Escape-Rx $repoN)/(\.claude/worktrees/[^/]+/)?glossary\.md$"
  }
  $insideRules += "^$(Escape-Rx $homeN)/docs/adr/[^/]+\.md$"
  $insideRules += "^$(Escape-Rx $homeN)/context\.md$"
  if ($tenant) { $insideRules += "^$(Escape-Rx $homeN)/state/status/$statusPrefix-$(Escape-Rx $tenant.ToLowerInvariant())\.md$" }
  $outsideRules = @()
  # Its memory and plans only. ~/.claude as a whole also holds agents/ (a junction to the fleet's role files), settings.json and CLAUDE.md.
  if ($profileN) { $outsideRules += "^$(Escape-Rx $profileN)/\.claude/(agent-memory/|plans/|projects/[^/]+/memory/)" }
  if ($tempN) { $outsideRules += "^$(Escape-Rx $tempN)/" }

  if ($tool -in @('Edit', 'Write', 'NotebookEdit', 'MultiEdit')) {
    $target = "$($inp.tool_input.file_path)"; if (-not $target) { $target = "$($inp.tool_input.notebook_path)" }
    $targetN = Normalize-Path $target "$($inp.cwd)"
    $inside = ($repoN -and $targetN.StartsWith("$repoN/")) -or $targetN.StartsWith("$homeN/")
    $ok = $false
    # Its own memory first (user-scope, ~/.claude): never inside a repo or the fleet by layout.
    if ($profileN -and $targetN -match "^$(Escape-Rx $profileN)/\.claude/(agent-memory/|plans/|projects/[^/]+/memory/)") { $ok = $true }
    $allowed = if ($inside) { $insideRules } else { $outsideRules }
    foreach ($rx in $allowed) { if ($ok) { break }; if ($targetN -match $rx) { $ok = $true; break } }
    if (-not $ok) {
      $reason = "$seat writes only ADR and glossary proposals (docs/adr/*.md, CONTEXT.md or GLOSSARY.md in the tenant repo, CONTEXT.md in the fleet), its own status file (state/status/$statusPrefix-<tenant>.md) and its own memory (the triage ledger is written through bin/triage.js only); '$target' is none of those. Product code is an IC's: put the change in the proposal's Scope and Red-tell for the IC $cite"
    }
  } elseif ($tool -in @('Bash', 'PowerShell')) {
    $cmd = "$($inp.tool_input.command)"
    $flat = $cmd -replace '\s+', ' '
    # A test run is "bare" when no argument after the runner names a file (a path
    # separator or a .js/.ts extension); flags alone do not narrow a suite.
    $bareRunner = $null
    foreach ($runner in @(
      @{ re = '(^|[\s;&|(])npm\s+(test|t|run\s+test(:server)?)\b(?<rest>[^;&|]*)';  what = 'the bare test suite (npm test with no file)' },
      @{ re = '(^|[\s;&|(])npx\s+jest\b(?<rest>[^;&|]*)';                           what = 'the bare jest suite (npx jest with no path)' },
      @{ re = '(^|[\s;&|(])node\s+--test\b(?<rest>[^;&|]*)';                        what = 'the bare node test runner (node --test with no file)' }
    )) {
      if ($flat -match $runner.re) {
        $rest = "$($Matches['rest'])"
        $namesFile = $false
        foreach ($token in ($rest -split '\s+' | Where-Object { $_ -and $_ -ne '--' })) { if ($token -match '[/\\]' -or $token -match '\.[jt]sx?$') { $namesFile = $true; break } }
        if (-not $namesFile) { $bareRunner = $runner.what; break }
      }
    }
    $rules = @(
      @{ re = '(^|[\s;&|(])npm\s+(run\s+)?test:server:(all|sweep)\b';                                             what = 'the long server suite (test:server:all / :sweep, 35 to 42 minutes)' },
      @{ re = '(^|[\s;&|(])(node|npm\s+run|npx)\s+\S*sync-[a-z]';                                                what = 'a sync-* script (production data, API quota)' },
      @{ re = '(^|[\s;&|(])gh\s+issue\s+edit\b.*--add-label\s+\S*\b(ready-for-agent|ready-for-human|needs-info)\b'; what = $null; approvalGated = $true }
      # Closes, merges, labels, gh api writes, pushes and nested interpreters are read from the tokenized words
      # in rule set 2's loop (Get-SeatGhRefusal, Get-SeatPushRefusal), never from flat text (fleet #471).
    )
    if ($bareRunner) { $reason = "$bareRunner is outside $seat's boundary: it may run ONE named test file (npm test -- <path>, node --test <file>) to confirm a red-tell and write everything else into the proposal's Repro: line for the IC; closing, merging, wontfix and duplicate are Cory's $cite" }
    foreach ($r in $rules) {
      if ($reason) { break }
      if ($r.approvalGated) { continue }   # routing labels are allowed here; the Approval that permits them is checked by the seat against the ledger (triage.js record refuses a finalize with no approval)
      if ($flat -match $r.re) {
        $reason = "$($r.what) is outside $seat's boundary: it may run ONE named test file (npm test -- <path>, node --test <file>) to confirm a red-tell and write everything else into the proposal's Repro: line for the IC; closing, merging, wontfix and duplicate are Cory's $cite"
        break
      }
    }
  } elseif ($tool -like 'mcp__claude_ai_Supabase__*' -or $tool -like 'mcp__claude_ai_Netlify__*updater*' -or $tool -like 'mcp__claude_ai_Netlify__*deploy*' -or $tool -like 'mcp__claude_ai_Netlify__import*') {
    $reason = "'$tool' reaches production data or a deploy; $seat reads code and tickets, never the shared Supabase database or Netlify. Name the query or check in the proposal's Repro: line for the IC $cite"
  }
}

if (-not $reason) { exit 0 }
$out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $reason } }
[Console]::Out.Write(($out | ConvertTo-Json -Compress -Depth 4))
exit 0
