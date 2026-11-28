# systemd-analyze verify emits one native dump block per requested unit.
# Keep order within command, environment and condition lists. Edges are sets.
/^[[:space:]]*[^[:alnum:][:space:]]+ Unit / {
    unit = substr($NF, 1, length($NF) - 1)
    target = unit ~ /^(shutdown|sockets|multi-user)\.target$/
    guarded = unit == "ceralive-provision.service" || unit == "ceralive-portal.socket" ||
              unit ~ /^ceralive-portal@.+\.service$/
    active = guarded || target
    if (active) { print unit; seen[unit] = 1 }
    command = ""
    order = 0
    next
}
!active { next }
{
    sub(/^[[:space:]]+/, "")
    if ($2 ~ /^Exec[[:alnum:]]+:$/ && $1 ~ /^[^[:alnum:]]+$/) {
        command = $2
        print unit, command
        next
    }
    if (command != "" && /^Command Line:/) {
        printf "%s %s %06d %s\n", unit, command, ++order, $0
        next
    }
    command = ""
    if (/ \((origin|destination)-[^)]*\)$/) {
        sub(/ \((origin|destination)-[^)]*\)$/, "")
        print unit, $0
    } else if (/^(Condition|Assert|Environment|PassEnvironment:|UnsetEnvironment:)/) {
        printf "%s %06d %s\n", unit, ++order, $0
    } else if (/^(Unit Load State|DefaultDependencies|StopWhenUnneeded|RefuseManual(Start|Stop)|IgnoreOnIsolate|SurviveFinalKillSignal|On(Success|Failure)JobMode|Type|RemainAfterExit|WatchdogSec|BindToDevice|FreeBind|RemoveOnStop|FileDescriptorName|Accept|MaxConnections[[:alnum:]]*|Service|Standard(Input|Output|Error)|Timeout[[:alnum:]]*|Restart[[:alnum:]]*|Runtime[[:alnum:]]*Sec|[[:alnum:]]*Kill[[:alnum:]]*|SendSIGHUP):/ ||
               /^Listen[[:alnum:]]*:/) {
        print unit, $0
    }
}
END {
    if (!seen[handler] || !seen["ceralive-provision.service"] || !seen["ceralive-portal.socket"] ||
        !seen["shutdown.target"] || !seen["sockets.target"] || !seen["multi-user.target"]) exit 1
}
