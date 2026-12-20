# systemd-analyze verify emits one native dump block per requested unit.
# Preserve the order of command, condition and execution context lists.
/^[[:space:]]*[^[:alnum:][:space:]]+ Unit / {
    unit = substr($NF, 1, length($NF) - 1)
    target = unit ~ /^(shutdown|sockets|multi-user)\.target$/
    guarded = unit == "ceralive-provision.service" || unit == "ceralive-provision-connect.service" ||
              unit == "ceralive-portal.socket" ||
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
    } else if (/^(Condition|Assert)/ ||
               $1 ~ /^(Environment(File)?|PassEnvironment|UnsetEnvironment|ExecSearchPath|WorkingDirectory|RootDirectory|RootImage|RootEphemeral|User|Group|SupplementaryGroups|DynamicUser|ProtectSystem|ProtectHome|ReadOnlyPaths|ReadWritePaths|InaccessiblePaths|ExecPaths|NoExecPaths|BindPaths|BindReadOnlyPaths|TemporaryFileSystem):$/) {
        printf "%s %06d %s\n", unit, ++order, $0
    } else if (/^(Unit Load State|DefaultDependencies|StopWhenUnneeded|RefuseManual(Start|Stop)|IgnoreOnIsolate|SurviveFinalKillSignal|On(Success|Failure)JobMode|Type|RemainAfterExit|WatchdogSec|BindToDevice|FreeBind|RemoveOnStop|FileDescriptorName|Accept|MaxConnections[[:alnum:]]*|Service|Standard(Input|Output|Error)|Timeout[[:alnum:]]*|StartLimit[[:alnum:]]*|Restart[[:alnum:]]*|Runtime[[:alnum:]]*Sec|[[:alnum:]]*Kill[[:alnum:]]*|SendSIGHUP):/ ||
               /^Listen[[:alnum:]]*:/) {
        print unit, $0
    }
}
END {
    count = split(handler " ceralive-provision.service ceralive-provision-connect.service ceralive-portal.socket shutdown.target sockets.target multi-user.target", required)
    for (i = 1; i <= count; i++) {
        if (seen[required[i]]) continue
        print "Native verification dump missing unit block: " required[i] > "/dev/stderr"
        missing = 1
    }
    if (missing) exit 1
}
