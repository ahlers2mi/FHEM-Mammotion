##############################################################################
# 98_Mammotion.pm
#
# FHEM-Modul fuer Mammotion Rasenmaeher (Luba, Yuka etc.)
# Kommuniziert via pymammotion Python-Bibliothek mit der Mammotion Cloud.
#
# Definition:
#   define <name> Mammotion <account> <password> [<device_name>]
#
# Beispiel:
#   define Yuka Mammotion 62525974 MeinPasswort Yuka-ABC123
#
##############################################################################

package main;

use strict;
use warnings;
use JSON;
use POSIX qw(strftime);
use IPC::Open3;
use Symbol 'gensym';

my $moduleName   = "Mammotion";
my $helperScript = "/opt/fhem/FHEM/mammotion_helper.py";
my $pythonBin    = "/usr/bin/python3.13";
my $MODULE_VERSION = "1.13.0";

my %sets = (
    "update"       => "noArg",
    "start"        => "noArg",
    "stop"         => "noArg",
    "pause"        => "noArg",
    "resume"       => "noArg",
    "return_home"  => "noArg",
    "leave_dock"   => "noArg",
    "along_border" => "noArg",
    "start_zone"   => "textField",
    "start_task"   => "textField",
    "task_collect" => "textField",
    "task_enabled" => "textField",
    "selectDevice" => "textField",
);

my %gets = (
    "devices" => "noArg",
    "zones"   => "noArg",
    "tasks"   => "noArg",
    "status"  => "noArg",
);

sub Mammotion_Initialize {
    my ($hash) = @_;

    $hash->{DefFn}    = "Mammotion_Define";
    $hash->{UndefFn}  = "Mammotion_Undef";
    $hash->{SetFn}    = "Mammotion_Set";
    $hash->{GetFn}    = "Mammotion_Get";
    $hash->{AttrFn}   = "Mammotion_Attr";
    $hash->{AttrList} = "disable:0,1 "
                      . "interval:60,120,300,600 "
                      . "python_bin "
                      . "helper_script "
                      . "app_version "
                      . "legacy_login:0,1 "
                      . "idleAlertHours "
                      . "idleAlertMode:unfertig,immer "
                      . "pauseAlertMinutes "
                      . $readingFnAttributes;
    $hash->{MODULE_VERSION} = $MODULE_VERSION;

    foreach my $d (keys %defs) {
        if (defined($defs{$d}{TYPE}) && $defs{$d}{TYPE} eq "Mammotion") {
            $defs{$d}{RUNNING} = 0;
            Log3($d, 3, "[$d] RUNNING-Flag beim Modulload zurueckgesetzt.");
        }
    }

    Log3(undef, 3, "[$moduleName] Modul geladen.");
}

sub Mammotion_Define {
    my ($hash, $def) = @_;
    my @args = split("[ \t][ \t]*", $def);

    if (@args < 4) {
        return "Verwendung: define <name> Mammotion <account> <password> [<device_name>]";
    }

    my $name       = $args[0];
    my $account    = $args[2];
    my $password   = $args[3];
    my $deviceName = $args[4] // "";

    $hash->{NAME}        = $name;
    $hash->{ACCOUNT}     = $account;
    $hash->{PASSWORD}    = $password;
    $hash->{DEVICE_NAME} = $deviceName;
    $hash->{IOT_ID}      = "";
    $hash->{STATE}       = "initialized";
    $hash->{MODULE_VERSION} = $MODULE_VERSION;
    $hash->{INTERVAL}    = AttrVal($name, "interval", 300);
    $hash->{RUNNING}     = 0;

    Log3($name, 3, "[$name] Mammotion definiert. Account: $account, Geraet: $deviceName");

    if (AttrVal($name, "disable", 0)) {
        readingsSingleUpdate($hash, "state", "disabled", 1);
        Log3($name, 3, "[$name] Modul ist deaktiviert (disable=1), Timer wird nicht gestartet.");
    } else {
        # Vorhandenen Timer entfernen: Define laeuft bei reload/modify erneut,
        # sonst entsteht je reload eine weitere Abruf-Kette (31.10.2026: 3 Abrufe
        # je 10 min statt einem).
        RemoveInternalTimer($hash, "Mammotion_UpdateTimer");
        InternalTimer(gettimeofday() + 30, "Mammotion_UpdateTimer", $hash, 0);
        readingsSingleUpdate($hash, "state", "initialized", 1);
    }

    return undef;
}

sub Mammotion_Undef {
    my ($hash, $arg) = @_;
    RemoveInternalTimer($hash);
    BlockingKill($hash->{helper}) if (defined($hash->{helper}));
    $hash->{RUNNING} = 0;
    return undef;
}

sub Mammotion_BuildSetList {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my %dynamic_sets = %sets;

    # Zones as dropdown for start_zone
    my $zones_json = ReadingsVal($name, "zones_json", "");
    if ($zones_json) {
        my $zones;
        eval { $zones = decode_json($zones_json) };
        if ($zones && @$zones) {
            my $zone_options = join(",", map { my $n = $_->{name}; $n =~ s/[ ,]/_/g; $n } @$zones);
            $dynamic_sets{"start_zone"} = $zone_options if $zone_options;
        }
    }

    # Tasks as dropdown for start_task
    my $tasks_json = ReadingsVal($name, "tasks_json", "");
    if ($tasks_json) {
        my $tasks;
        eval { $tasks = decode_json($tasks_json) };
        if ($tasks && @$tasks) {
            my $task_options = join(",", map { my $n = $_->{name}; $n =~ s/[ ,]/_/g; $n } @$tasks);
            $dynamic_sets{"start_task"} = $task_options if $task_options;
        }
    }

    return join(" ", map {
        $dynamic_sets{$_} eq "noArg" ? "$_:noArg" : "$_:$dynamic_sets{$_}"
    } sort keys %dynamic_sets);
}

sub Mammotion_BuildGetList {
    my ($hash) = @_;
    my %dynamic_gets = %gets;

    return join(" ", map {
        $dynamic_gets{$_} eq "noArg" ? "$_:noArg" : "$_:$dynamic_gets{$_}"
    } sort keys %dynamic_gets);
}

sub Mammotion_Set {
    my ($hash, $name, $cmd, @args) = @_;

    if ($cmd eq "?") {
        return "Unknown argument $cmd, choose one of " . Mammotion_BuildSetList($hash);
    }

    if (AttrVal($name, "disable", 0)) {
        return "[$name] Modul ist deaktiviert (disable=1). Bitte erst 'attr $name disable 0' setzen.";
    }

    if (!exists($sets{$cmd})) {
        return "Unknown argument $cmd, choose one of " . Mammotion_BuildSetList($hash);
    }

    if ($cmd eq "update") {
        Log3($name, 4, "[$name] Manuelles Update angefordert.");
        Mammotion_FetchDevices($hash);
        return undef;
    }

    if ($cmd eq "selectDevice") {
        if (!@args) {
            return "Bitte Geraetename angeben: set $name selectDevice <device_name>";
        }
        my $selectedDevice = join(" ", @args);
        $hash->{DEVICE_NAME} = $selectedDevice;
        $hash->{IOT_ID}      = "";
        Log3($name, 3, "[$name] Geraet gewaehlt: $selectedDevice");
        readingsSingleUpdate($hash, "selected_device", $selectedDevice, 1);
        Mammotion_FetchDevices($hash);
        return undef;
    }

    my $deviceName = $hash->{DEVICE_NAME};
    my $iotId      = $hash->{IOT_ID};
    if (!$iotId) {
        $iotId = ReadingsVal($name, "iot_id", "");
    }

    if (!$deviceName || !$iotId) {
        return "Kein Geraet oder IoT-ID. Bitte erst: set $name update";
    }

    if ($cmd eq "start_zone") {
        if (!@args) {
            my $zones_json = ReadingsVal($name, "zones_json", "");
            if ($zones_json) {
                my $zones;
                eval { $zones = decode_json($zones_json) };
                if ($zones && @$zones) {
                    return "Bitte Zone-Hash oder Name angeben: set $name start_zone <hash_oder_name>\nVerfuegbare Zonen: " .
                           join(", ", map { "$_->{name} (Hash: $_->{hash})" } @$zones);
                }
            }
            return "Bitte Zone-Hash oder Name angeben: set $name start_zone <hash_oder_name>. Erst 'get $name zones' ausfuehren.";
        }
        my $zone_input = join(" ", @args);
        my $zone_hash  = $zone_input;

        # If not a pure integer: try to resolve by name
        if ($zone_input !~ /^\d+$/) {
            my $zones_json = ReadingsVal($name, "zones_json", "");
            if ($zones_json) {
                my $zones;
                eval { $zones = decode_json($zones_json) };
                if ($zones && @$zones) {
                    my ($found) = grep { lc($_->{name}) eq lc($zone_input) } @$zones;
                    if ($found) {
                        $zone_hash = $found->{hash};
                    } else {
                        my $available = join(", ", map { "$_->{name} (Hash: $_->{hash})" } @$zones);
                        return "Zone '$zone_input' nicht gefunden. Verfuegbare Zonen: $available";
                    }
                }
            }
        }

        Log3($name, 3, "[$name] Starte Zone: $zone_hash (Eingabe: $zone_input)");
        Mammotion_SendCommand($hash, "start_zone", $deviceName, $iotId, $zone_hash);
        return undef;
    }

    if ($cmd eq "task_collect") {
        # Abladeintervall (m2) einer gespeicherten Aufgabe setzen (v1.11.0):
        #   set <name> task_collect <Aufgabe> <m2>
        my $m2 = pop @args;
        my $task_input = join(" ", @args);
        return "Aufruf: set $name task_collect <Aufgabe> <m2>  (z. B. MagnolieSammeln 6)"
            if (!defined($m2) || $m2 !~ /^\d+$/ || $task_input eq "");
        return "m2 muss zwischen 1 und 99 liegen" if ($m2 < 1 || $m2 > 99);
        my $plan_id = Mammotion_FindPlanId($name, $task_input);
        return "Aufgabe '$task_input' nicht gefunden. Erst 'get $name tasks' ausfuehren." if (!$plan_id);
        Log3($name, 3, "[$name] Abladeintervall: $task_input (plan_id $plan_id) -> $m2 m2");
        readingsSingleUpdate($hash, "task_collect_result", "laeuft: $task_input -> $m2 m2", 1);
        Mammotion_SendCommand($hash, "set_task_collect", $deviceName, $iotId, $plan_id, $m2);
        return undef;
    }

    if ($cmd eq "task_enabled") {
        # Aufgabe ein-/ausschalten (v1.12.0): set <name> task_enabled <Aufgabe> 0|1
        my $on = pop @args;
        my $task_input = join(" ", @args);
        return "Aufruf: set $name task_enabled <Aufgabe> 0|1  (z. B. MagnolieSammeln 0)"
            if (!defined($on) || $on !~ /^[01]$/ || $task_input eq "");
        my $plan_id = Mammotion_FindPlanId($name, $task_input);
        return "Aufgabe '$task_input' nicht gefunden. Erst 'get $name tasks' ausfuehren." if (!$plan_id);
        Log3($name, 3, "[$name] Aufgabe " . ($on ? "ein" : "aus") . ": $task_input (plan_id $plan_id)");
        readingsSingleUpdate($hash, "task_collect_result", "laeuft: $task_input " . ($on ? "ein" : "aus"), 1);
        Mammotion_SendCommand($hash, "set_task_enabled", $deviceName, $iotId, $plan_id, $on);
        return undef;
    }

    if ($cmd eq "start_task") {
        if (!@args) {
            my $tasks_json = ReadingsVal($name, "tasks_json", "");
            if ($tasks_json) {
                my $tasks;
                eval { $tasks = decode_json($tasks_json) };
                if ($tasks && @$tasks) {
                    return "Bitte Task-Name angeben: set $name start_task <name>\nVerfuegbare Aufgaben: " .
                           join(", ", map { "$_->{name}" } @$tasks);
                }
            }
            return "Bitte Task-Name angeben: set $name start_task <name>. Erst 'get $name tasks' ausfuehren.";
        }
        my $task_input = join(" ", @args);

        # Look up plan_id from tasks_json (dropdown sends underscores instead of spaces)
        my $plan_id_to_use;
        my $tasks_json = ReadingsVal($name, "tasks_json", "");
        if ($tasks_json) {
            my $tasks;
            eval { $tasks = decode_json($tasks_json) };
            if ($tasks && @$tasks) {
                for my $t (@$tasks) {
                    my $tname = $t->{name} // "";
                    (my $tname_norm = $tname) =~ s/[ ,]/_/g;
                    if (   lc($tname_norm) eq lc($task_input)
                        || lc($tname)      eq lc($task_input)
                        || ($t->{id} // "") eq $task_input)
                    {
                        $plan_id_to_use = $t->{plan_id};
                        last;
                    }
                }
                if (!$plan_id_to_use) {
                    my $available = join(", ", map { $_->{name} } @$tasks);
                    return "Aufgabe '$task_input' nicht gefunden. Verfuegbare Aufgaben: $available";
                }
            }
        }
        if (!$plan_id_to_use) {
            return "Task '$task_input' nicht gefunden. Bitte erst 'get $name tasks' ausfuehren.";
        }

        Log3($name, 3, "[$name] Starte Aufgabe: $task_input (plan_id: $plan_id_to_use)");
        Mammotion_SendCommand($hash, "start_task", $deviceName, $iotId, $plan_id_to_use);
        return undef;
    }

    my %cmd_map = (
        "start"        => "start_mowing",
        "stop"         => "stop_mowing",
        "pause"        => "pause_mowing",
        "resume"       => "resume_mowing",
        "return_home"  => "return_home",
        "leave_dock"   => "leave_dock",
        "along_border" => "along_border",
    );

    if (exists($cmd_map{$cmd})) {
        my $action = $cmd_map{$cmd};
        Log3($name, 3, "[$name] Befehl: $cmd -> $action");
        Mammotion_SendCommand($hash, $action, $deviceName, $iotId);
        return undef;
    }

    return undef;
}

sub Mammotion_Get {
    my ($hash, $name, $cmd, @args) = @_;

    if ($cmd eq "?") {
        return "Unknown argument $cmd, choose one of " . Mammotion_BuildGetList($hash);
    }

    if (AttrVal($name, "disable", 0)) {
        return "[$name] Modul ist deaktiviert (disable=1). Bitte erst 'attr $name disable 0' setzen.";
    }

    if (!exists($gets{$cmd})) {
        return "Unknown argument $cmd, choose one of " . Mammotion_BuildGetList($hash);
    }

    if ($cmd eq "devices") {
        my $json = ReadingsVal($name, "device_list_json", undef);
        if (!$json) {
            return "Keine Geraete. Bitte erst: set $name update";
        }
        my $devices;
        eval { $devices = decode_json($json) };
        if ($@ || !$devices) {
            return "Fehler beim Lesen der Geraete.";
        }
        my $out = "Gefundene Geraete (" . scalar(@$devices) . "):\n";
        $out .= "-" x 60 . "\n";
        my $i = 1;
        for my $d (@$devices) {
            my $st = ($d->{status} == 1) ? "online" : "offline";
            $out .= sprintf("%d. %-25s  Typ: %-15s  Status: %s\n",
                $i++,
                $d->{device_name} // "unbekannt",
                $d->{device_type} // "unbekannt",
                $st
            );
            $out .= sprintf("   IoT-ID:  %s\n", $d->{iot_id}      // "");
            $out .= sprintf("   Serie:   %s\n", $d->{series}      // "");
            $out .= sprintf("   Aktiv:   %s\n", $d->{active_time} // "");
            $out .= "\n";
        }
        return $out;
    }

    if ($cmd eq "zones") {
        my $deviceName = $hash->{DEVICE_NAME};
        my $iotId      = $hash->{IOT_ID} // ReadingsVal($name, "iot_id", "");
        if (!$deviceName || !$iotId) {
            return "Kein Geraet. Bitte erst: set $name update";
        }
        Log3($name, 3, "[$name] Zonen-Abfrage gestartet...");
        Mammotion_SendCommand($hash, "get_zones", $deviceName, $iotId);
        return "Zonen werden abgefragt, bitte kurz warten...";
    }

    if ($cmd eq "tasks") {
        my $deviceName = $hash->{DEVICE_NAME};
        my $iotId      = $hash->{IOT_ID} // ReadingsVal($name, "iot_id", "");
        if (!$deviceName || !$iotId) {
            return "Kein Geraet. Bitte erst: set $name update";
        }
        Log3($name, 3, "[$name] Aufgaben-Abfrage gestartet...");
        Mammotion_SendCommand($hash, "get_tasks", $deviceName, $iotId);
        return "Aufgaben werden abgefragt, bitte kurz warten...";
    }

    if ($cmd eq "status") {
        my $state    = ReadingsVal($name, "state",        "unbekannt");
        my $devname  = ReadingsVal($name, "device_name",  "unbekannt");
        my $devtype  = ReadingsVal($name, "device_type",  "unbekannt");
        my $iot_id   = ReadingsVal($name, "iot_id",       "unbekannt");
        my $battery  = ReadingsVal($name, "battery",      "?");
        my $work     = ReadingsVal($name, "work_state",   "?");
        my $charge   = ReadingsVal($name, "charge_state", "?");
        my $last_upd = ReadingsVal($name, "last_update",  "nie");
        my $last_err = ReadingsVal($name, "last_error",   "");
        my $last_cmd = ReadingsVal($name, "last_command", "");

        my $out = "Status von $name:\n";
        $out .= "-" x 40 . "\n";
        $out .= "  Geraet:         $devname\n";
        $out .= "  Typ:            $devtype\n";
        $out .= "  IoT-ID:         $iot_id\n";
        $out .= "  Cloud-Status:   $state\n";
        $out .= "  Arbeitsstatus:  $work\n";
        $out .= "  Ladestatus:     $charge\n";
        $out .= "  Akku:           $battery%\n";
        $out .= "  Letzter Befehl: $last_cmd\n" if $last_cmd;
        $out .= "  Letztes Update: $last_upd\n";
        $out .= "  Letzter Fehler: $last_err\n" if $last_err;

        my $zones_json = ReadingsVal($name, "zones_json", "");
        if ($zones_json) {
            my $zones;
            eval { $zones = decode_json($zones_json) };
            if ($zones && @$zones) {
                $out .= "\n  Verfuegbare Zonen (" . scalar(@$zones) . "):\n";
                for my $z (@$zones) {
                    $out .= sprintf("    Hash: %-12s  Name: %s\n",
                        $z->{hash} // "?",
                        $z->{name} // "unbekannt"
                    );
                }
            }
        }

        my $tasks_json = ReadingsVal($name, "tasks_json", "");
        if ($tasks_json) {
            my $tasks;
            eval { $tasks = decode_json($tasks_json) };
            if ($tasks && @$tasks) {
                $out .= "\n  Verfuegbare Aufgaben (" . scalar(@$tasks) . "):\n";
                for my $t (@$tasks) {
                    $out .= sprintf("    ID: %-6s  Name: %s\n",
                        $t->{id}   // "?",
                        $t->{name} // "unbekannt"
                    );
                }
            }
        }
        return $out;
    }

    return undef;
}

sub Mammotion_Attr {
    my ($cmd, $name, $attr, $val) = @_;
    my $hash = $defs{$name};

    if ($attr eq "disable") {
        if ($cmd eq "set" && $val) {
            # Disable: stop timers, kill running helper, set state
            RemoveInternalTimer($hash);
            if (defined($hash->{helper})) {
                BlockingKill($hash->{helper});
                delete $hash->{helper};
            }
            $hash->{RUNNING} = 0;
            readingsSingleUpdate($hash, "state", "disabled", 1);
            Log3($name, 3, "[$name] Modul deaktiviert.");
        } else {
            # Enable (del or set 0): restart timer
            readingsSingleUpdate($hash, "state", "initialized", 1);
            InternalTimer(gettimeofday() + 30, "Mammotion_UpdateTimer", $hash, 0);
            Log3($name, 3, "[$name] Modul aktiviert, Timer gestartet.");
        }
        return undef;
    }

    if ($attr eq "interval") {
        RemoveInternalTimer($hash);
        $hash->{INTERVAL} = $val;
        InternalTimer(gettimeofday() + $val, "Mammotion_UpdateTimer", $hash, 0);
        Log3($name, 3, "[$name] Polling-Intervall geaendert: $val Sekunden");
    }

    return undef;
}

sub Mammotion_UpdateTimer {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    return if AttrVal($name, "disable", 0);

    Mammotion_FetchDevices($hash);

    my $interval = AttrVal($name, "interval", $hash->{INTERVAL} // 300);
    RemoveInternalTimer($hash, "Mammotion_UpdateTimer");
    InternalTimer(gettimeofday() + $interval, "Mammotion_UpdateTimer", $hash, 0);
}

sub Mammotion_FetchDevices {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    if ($hash->{RUNNING}) {
        Log3($name, 3, "[$name] Aufruf laeuft bereits, ueberspringe.");
        return;
    }

    my $py     = AttrVal($name, "python_bin",    $pythonBin);
    my $script = AttrVal($name, "helper_script", $helperScript);

    if (!-f $script) {
        Log3($name, 1, "[$name] FEHLER: Helper nicht gefunden: $script");
        readingsSingleUpdate($hash, "last_error", "Helper nicht gefunden", 1);
        readingsSingleUpdate($hash, "state", "error", 1);
        return;
    }

    Log3($name, 4, "[$name] Starte Python-Aufruf (get_devices)...");
    $hash->{RUNNING} = 1;
    readingsSingleUpdate($hash, "state", "updating", 1);

    my $arg = join("\x1F", $name, $hash->{ACCOUNT}, $hash->{PASSWORD},
                   $py, $script, "get_devices");

    $hash->{helper} = BlockingCall(
        "Mammotion_PythonCall",
        $arg,
        "Mammotion_PythonDone",
        60,
        "Mammotion_PythonTimeout",
        $hash
    );

    if (!defined($hash->{helper})) {
        Log3($name, 2, "[$name] BlockingCall fehlgeschlagen!");
        $hash->{RUNNING} = 0;
        readingsSingleUpdate($hash, "state", "error", 1);
    } else {
        # Watchdog: 30s buffer on top of the 60s BlockingCall timeout
        InternalTimer(gettimeofday() + 90, "Mammotion_WatchdogReset", $hash, 0);
    }
}

# Aufgabe (Name, Name mit _ statt Leerzeichen, oder ID) -> plan_id aus tasks_json
sub Mammotion_FindPlanId {
    my ($name, $input) = @_;
    my $tasks;
    eval { $tasks = decode_json(ReadingsVal($name, "tasks_json", "[]")) };
    return undef if (!$tasks || ref($tasks) ne 'ARRAY');
    for my $t (@$tasks) {
        my $tname = $t->{name} // "";
        (my $norm = $tname) =~ s/[ ,]/_/g;
        return $t->{plan_id}
            if (lc($norm) eq lc($input) || lc($tname) eq lc($input) || ($t->{id} // "") eq $input);
    }
    return undef;
}

sub Mammotion_SendCommand {
    my ($hash, $action, $deviceName, $iotId, @extra) = @_;
    my $name = $hash->{NAME};

    if ($hash->{RUNNING}) {
        Log3($name, 3, "[$name] Aufruf laeuft bereits, ueberspringe: $action");
        return;
    }

    my $py     = AttrVal($name, "python_bin",    $pythonBin);
    my $script = AttrVal($name, "helper_script", $helperScript);

    Log3($name, 3, "[$name] Sende Befehl: $action an $deviceName");
    $hash->{RUNNING} = 1;
    readingsSingleUpdate($hash, "state", "sending", 1);

    my $arg = join("\x1F", $name, $hash->{ACCOUNT}, $hash->{PASSWORD},
                   $py, $script, $action, $deviceName, $iotId, @extra);

    my $timeout = ($action eq "get_zones") ? 240 :
                  ($action eq "start_zone") ? 240 :
                  ($action =~ /^set_task_(collect|enabled)$/) ? 230 :
                  ($action =~ /^(get_tasks|start_task)$/) ? 180 :
                  ($action eq "get_status") ? 90 : 90;

    $hash->{helper} = BlockingCall(
        "Mammotion_PythonCall",
        $arg,
        "Mammotion_PythonDone",
        $timeout,
        "Mammotion_PythonTimeout",
        $hash
    );

    if (!defined($hash->{helper})) {
        Log3($name, 2, "[$name] BlockingCall fuer $action fehlgeschlagen!");
        $hash->{RUNNING} = 0;
        readingsSingleUpdate($hash, "state", "error", 1);
    } else {
        # Watchdog: BlockingCall-Timeout + 30s Puffer
        my $watchdog_timeout = ($action eq "get_zones") ? 270 :
                               ($action eq "start_zone") ? 270 :
                               ($action =~ /^set_task_(collect|enabled)$/) ? 260 :
                               ($action =~ /^(get_tasks|start_task)$/) ? 210 :
                               ($action eq "get_status") ? 120 : 120;
        InternalTimer(gettimeofday() + $watchdog_timeout, "Mammotion_WatchdogReset", $hash, 0);
    }
}

sub Mammotion_PythonCall {
    my ($arg) = @_;

    my ($name, $account, $password, $py, $script, $action, @params) = split(/\x1F/, $arg);

    Log3($name, 5, "[$name] Fuehre aus: $py $script <account> <password> $action @params");

    my $stderr_fh = gensym;
    my ($stdout_content, $stderr_content) = ("", "");

    eval {
        my @cmd = ($py, $script, $account, $password, $action, @params);
        # Optionaler App-Version-Header fuer den Mammotion-Login (Attribut
        # app_version). Leer = App-Version der installierten pymammotion nutzen.
        my $app_version = AttrVal($name, "app_version", "");
        push @cmd, "--app-version", $app_version if ($app_version ne "");
        # Optional: Cloud-Login ueber den alten login statt login_v2.
        push @cmd, "--legacy-login" if AttrVal($name, "legacy_login", 0);
        my $fhem_verbose = AttrVal($name, "verbose", 3);
        push @cmd, "-v" if $fhem_verbose >= 5;
        my $pid = open3(my $stdin, my $stdout, $stderr_fh, @cmd);
        close($stdin);

        while (my $line = <$stdout>) {
            $stdout_content .= $line;
        }
        while (my $line = <$stderr_fh>) {
            $stderr_content .= $line;
        }
        waitpid($pid, 0);
    };

    my $exit_code = $? >> 8;

    if ($@) {
        return "$name|ERROR|open3-Fehler";
    }

    if ($stderr_content) {
        Log3($name, 4, "[$name] Python stderr: $stderr_content");
    }

    if ($exit_code != 0) {
        # Fehlertext aufbereiten: BlockingCall reicht das Ergebnis als
        # single-quoted Perl-String an einen eval weiter
        # ({Mammotion_PythonDone('...')}). Ein eingebettetes Newline, ein
        # Anfuehrungszeichen oder ein abschliessender Backslash bricht den
        # eval ab ("Cant find string terminator ... before EOF"). Dadurch
        # wuerde Mammotion_PythonDone nie laufen und RUNNING haengenbleiben.
        my $errtext = ($stdout_content ne "") ? $stdout_content : $stderr_content;
        $errtext =~ s/[\r\n]+/ /g;     # Newlines -> Leerzeichen
        $errtext =~ s/\\/ /g;          # Backslashes entfernen
        $errtext =~ s/'//g;
        $errtext =~ s/"//g;
        $errtext =~ s/\s+/ /g;
        $errtext =~ s/^\s+|\s+$//g;
        $errtext = substr($errtext, 0, 300) . "..." if (length($errtext) > 300);
        return "$name|ERROR|Exit-Code $exit_code: $errtext";
    }

    my $json_line = "";
    for my $line (reverse split(/\n/, $stdout_content)) {
        $line =~ s/^\s+|\s+$//g;
        if ($line =~ /^\{/) {
            $json_line = $line;
            last;
        }
    }

    if (!$json_line) {
        return "$name|ERROR|Keine JSON-Ausgabe";
    }

    return "$name|OK|$json_line";
}

# Ergebnis von set_task_collect: Kontrollwerte in die task_N_*-Readings
sub Mammotion_TaskCollectDone {
    my ($hash, $j, $timestamp) = @_;
    my $name  = $hash->{NAME};
    my $after = $j->{after} // {};
    my $pid   = $j->{plan_id} // "";
    my $tasks;
    eval { $tasks = decode_json(ReadingsVal($name, "tasks_json", "[]")) };
    my ($i, $tname) = (undef, $pid);
    if ($tasks && ref($tasks) eq 'ARRAY') {
        for my $k (0 .. $#$tasks) {
            if (($tasks->[$k]{plan_id} // "") eq $pid) { $i = $k; $tname = $tasks->[$k]{name}; last; }
        }
    }
    my $extra = @{$j->{also_changed} // []} ? " (ausserdem geaendert: " . join(",", @{$j->{also_changed}}) . ")" : "";
    my $txt;
    if (($j->{action} // "") eq "set_task_enabled") {
        my $an = $after->{enabled} ? "ein" : "aus";
        $txt = $j->{unchanged} ? "$tname: schon $an, nichts geaendert" : "$tname: $an ok$extra";
    } else {
        $txt = $j->{unchanged}
            ? "$tname: schon " . ($after->{collect_freq} // "?") . " m2, nichts geaendert"
            : "$tname: " . ($j->{before}{collect_freq} // "?") . " -> " . ($after->{collect_freq} // "?") . " m2 ok$extra";
    }
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "task_collect_result", $txt);
    if (defined $i && ref($after) eq 'HASH' && %$after) {
        readingsBulkUpdate($hash, "task_${i}_collect_freq", $after->{collect_freq} // "");
        readingsBulkUpdate($hash, "task_${i}_job_cfg",      $after->{job_cfg}      // "");
        readingsBulkUpdate($hash, "task_${i}_enabled",      defined($after->{enabled}) ? ($after->{enabled} ? 1 : 0) : "");
        readingsBulkUpdate($hash, "task_${i}_reserved",     join(",", @{$after->{reserved_raw} // []}));
        readingsBulkUpdate($hash, "task_${i}_detail",       encode_json($after));
    }
    readingsBulkUpdate($hash, "last_update", $timestamp);
    readingsBulkUpdate($hash, "last_error",  "");
    readingsBulkUpdate($hash, "state", "online");
    readingsEndUpdate($hash, 1);
    Log3($name, 3, "[$name] Abladeintervall: $txt");
    return;
}

sub Mammotion_PythonDone {
    my ($result) = @_;

    my ($name, $status, $data) = split(/\|/, $result, 3);
    my $hash = $defs{$name};

    if (!$hash) {
        Log3($name, 1, "[$name] PythonDone: Hash nicht gefunden!");
        return;
    }

    delete $hash->{helper};
    $hash->{RUNNING} = 0;
    RemoveInternalTimer($hash, "Mammotion_WatchdogReset");

    my $timestamp = strftime("%Y-%m-%d %H:%M:%S", localtime());

    if ($status eq "ERROR") {
        Log3($name, 2, "[$name] Fehler: $data");
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "last_error",  $data);
        readingsBulkUpdate($hash, "state",       "error");
        readingsBulkUpdate($hash, "last_update", $timestamp);
        readingsEndUpdate($hash, 1);
        return;
    }

    my $json_data;
    eval { $json_data = decode_json($data) };
    if ($@) {
        Log3($name, 2, "[$name] JSON-Parse-Fehler");
        readingsSingleUpdate($hash, "last_error", "JSON-Parse-Fehler", 1);
        readingsSingleUpdate($hash, "state", "error", 1);
        return;
    }

    if (!$json_data->{ok}) {
        my $err = $json_data->{error} // "unbekannt";
        Log3($name, 2, "[$name] API-Fehler: $err");
        readingsSingleUpdate($hash, "last_error", $err, 1);
        readingsSingleUpdate($hash, "state", "error", 1);
        return;
    }

    my $action = $json_data->{action} // "";

    if ($action eq "" || $action eq "get_devices") {
        Mammotion_ProcessDevices($hash, $json_data, $timestamp);
        return;
    }

    if ($action eq "get_zones") {
        my @zones = @{$json_data->{zones} // []};
        Log3($name, 3, "[$name] " . scalar(@zones) . " Zonen gefunden.");

        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "zones_json",  encode_json(\@zones));
        readingsBulkUpdate($hash, "zones_count", scalar @zones);
        readingsBulkUpdate($hash, "last_update", $timestamp);
        readingsBulkUpdate($hash, "last_error",  "");

        my $i = 0;
        for my $z (@zones) {
            readingsBulkUpdate($hash, "zone_${i}_hash", $z->{hash} // "");
            readingsBulkUpdate($hash, "zone_${i}_name", $z->{name} // "");
            $i++;
        }
        readingsBulkUpdate($hash, "state", "online");
        readingsEndUpdate($hash, 1);

        for my $z (@zones) {
            Log3($name, 3, "[$name] Zone: $z->{name} (Hash: $z->{hash})");
        }
        return;
    }

    if ($action eq "get_tasks") {
        my @tasks = @{$json_data->{tasks} // []};
        Log3($name, 3, "[$name] " . scalar(@tasks) . " Aufgaben gefunden.");

        # Debug-Info loggen wenn vorhanden
        if (defined $json_data->{debug} && ref($json_data->{debug}) eq 'HASH') {
            my $debug = $json_data->{debug};
            Log3($name, 3, "[$name] DEBUG mower-Attribute: " . join(", ", keys %$debug));
            for my $k (sort keys %$debug) {
                Log3($name, 4, "[$name] DEBUG $k = $debug->{$k}");
            }
        }

        # tasks_json bleibt schlank (id/name/zones/plan_id) - die Details der
        # Aufgaben (v1.10.0, nur lesend) stehen in eigenen Readings.
        my @slim = map { my %c = %$_; delete $c{detail}; \%c } @tasks;

        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "tasks_json",  encode_json(\@slim));
        readingsBulkUpdate($hash, "tasks_count", scalar @tasks);
        readingsBulkUpdate($hash, "last_update", $timestamp);
        readingsBulkUpdate($hash, "last_error",  "");

        my $i = 0;
        for my $t (@tasks) {
            readingsBulkUpdate($hash, "task_${i}_id",   $t->{id}   // "");
            readingsBulkUpdate($hash, "task_${i}_name",  $t->{name} // "");
            my $d = $t->{detail};
            if (ref($d) eq 'HASH') {
                readingsBulkUpdate($hash, "task_${i}_collect_freq", $d->{collect_freq} // "");
                readingsBulkUpdate($hash, "task_${i}_job_cfg",      $d->{job_cfg}      // "");
                readingsBulkUpdate($hash, "task_${i}_enabled",      defined($d->{enabled}) ? ($d->{enabled} ? 1 : 0) : "");
                readingsBulkUpdate($hash, "task_${i}_reserved",     join(",", @{$d->{reserved_raw} // []}));
                readingsBulkUpdate($hash, "task_${i}_detail",       encode_json($d));
            }
            $i++;
        }
        readingsBulkUpdate($hash, "state", "online");
        readingsEndUpdate($hash, 1);

        for my $t (@tasks) {
            Log3($name, 3, "[$name] Aufgabe: $t->{name} (ID: $t->{id})");
        }
        return;
    }

    if ($action =~ /^set_task_(collect|enabled)$/) {
        Mammotion_TaskCollectDone($hash, $json_data, $timestamp);
        return;
    }

    if ($action =~ /^(start_mowing|stop_mowing|pause_mowing|resume_mowing|return_home|leave_dock|along_border|start_zone|start_task)$/) {
        Log3($name, 3, "[$name] Befehl erfolgreich: $action");
        my %state_map = (
            "start_mowing"  => "mowing",
            "stop_mowing"   => "idle",
            "pause_mowing"  => "paused",
            "resume_mowing" => "mowing",
            "return_home"   => "returning",
            "leave_dock"    => "online",
            "along_border"  => "border_mode",
            "start_zone"    => "mowing",
            "start_task"    => "mowing",
        );
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "last_command", $action);
        readingsBulkUpdate($hash, "last_update",  $timestamp);
        readingsBulkUpdate($hash, "last_error",   "");
        readingsBulkUpdate($hash, "state",        $state_map{$action} // "online");
        readingsEndUpdate($hash, 1);
        return;
    }

    if ($action eq "get_status") {
        Mammotion_ProcessStatus($hash, $json_data, $timestamp);
        return;
    }
}

sub Mammotion_ProcessStatus {
    my ($hash, $data, $timestamp) = @_;
    my $name = $hash->{NAME};

    # Helper ab 1.8.0: Statusreport kam nicht rechtzeitig -> keine Werte
    # anfassen (frueher: Akku 0 / "nicht aktiv"), nur Zeitpunkt nachhalten.
    if ($data->{no_report}) {
        Log3($name, 3, "[$name] Status: kein Report vom Maeher nach "
                     . ($data->{waited} // "?") . " s - Werte unveraendert");
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "last_update", $timestamp);
        readingsBulkUpdate($hash, "last_error",  "");
        readingsBulkUpdate($hash, "state",       "online");
        readingsEndUpdate($hash, 1);
        return;
    }

    my $charge_state = $data->{charge_state} // 0;
#   my $battery      = $data->{battery}      // 0;
    my $battery      = $data->{battery};
    my $work_state   = $data->{work_state}   // 0;

    # Akku 0 % nur glauben, wenn der Maeher auch einen Arbeitszustand meldet.
    # Die Cloud liefert zwischendurch leere Datensaetze (battery 0, work_state 0
    # "nicht aktiv", charge_state 0) - am 31.10.2026 beim Maehen alle ~30 min,
    # jedes Mal mit falscher "Batterie 0 Prozent"-Warnung. Fehlt battery oder
    # kommt 0 zusammen mit work_state 0, bleibt der letzte gueltige Wert stehen.
    my $battery_raw = defined($battery) ? $battery : "(fehlt)";
    if (!defined($battery) || ($battery == 0 && $work_state == 0)) {
        my $last = ReadingsVal($name, "battery", "");
        if ($last ne "") {
            Log3($name, 4, "[$name] Akku=$battery_raw ohne Arbeitszustand verworfen, behalte $last%");
            $battery = undef;
        } else {
            $battery //= 0;
        }
    }

    my %charge_texts = (0 => "nicht laden", 1 => "laden", 2 => "voll");
    my $charge_text  = $charge_texts{$charge_state} // "unbekannt ($charge_state)";

    my %work_texts = (
        0  => "nicht aktiv",
        1  => "online",
        2  => "offline",
        8  => "deaktiviert",
        10 => "initialisierung",
        11 => "bereit",
        12 => "nicht verbunden",
        13 => "maeht",
        14 => "faehrt_zur_station",
        15 => "laedt",
        16 => "update",
        17 => "gesperrt",
        19 => "pausiert",
        20 => "manuelles_mähen",
        22 => "update_erfolgreich",
        23 => "ota_update_fehler",
        31 => "bereich_einzeichnen",
        32 => "hindernis_einzeichnen",
        34 => "kanal_einzeichnen",
        35 => "loeschen",
        36 => "grenze_bearbeiten",
        37 => "positionsfehler",
        38 => "grenzueberschreitung",
        39 => "ladepause",
    );
    my $work_text = $work_texts{$work_state} // "unbekannt ($work_state)";

    # Aktivitaet nachhalten. Die API sagt nur, WAS der Maeher gerade tut -
    # nicht seit wann und nicht, wann er zuletzt gemaeht hat. Genau das fehlt,
    # wenn er nach Regen in "pausiert" stehen bleibt und tagelang nichts tut:
    # kein Fehler, Akku 100 %, work_state unauffaellig. Vorher: zweimal 3,5 Tage
    # "pausiert" (19.-23.08. und 29.08.-01.09.), ohne dass irgendetwas darauf
    # hingewiesen haette. Darum:
    #   work_state_since  Zeitpunkt des letzten Zustandswechsels
    #   last_mowing       zuletzt beim Maehen gesehen (13 maeht, 20 manuell)
    #   idle_hours        Stunden seit last_mowing, je Poll neu (numerisch,
    #                     fuer Schwellwerte: FHEMVIZ vizAlert idle_hours>=48)
    #   idle_alert        Klartext, sobald idle_hours >= attr idleAlertHours
    #                     (Standard 48, 0 = aus), sonst leer - fuer die
    #                     Hinweis-Leiste und als Notify-Ausloeser.
    # Achtung Polling: mit interval 600 wird ein Maehlauf unter 10 Minuten
    # nicht zwingend gesehen. Ohne bekanntes last_mowing zaehlt die Zeit ab
    # dem ersten Poll - lieber ein spaeter Hinweis als gar keiner.
    my $now        = time();
    my $prev_state = ReadingsVal($name, "work_state", "");
    my $mowing     = ($work_state == 13 || $work_state == 20) ? 1 : 0;
    my $last_mow   = ReadingsVal($name, "last_mowing", "");
    $last_mow = FmtDateTime($now) if ($mowing || $last_mow eq "");
    my $idle_h = ($now - time_str2num($last_mow)) / 3600;
    $idle_h = 0 if ($idle_h < 0);
    my $limit = AttrVal($name, "idleAlertHours", 48);
    # v1.13.0: Hinweis nur, wenn ein Auftrag OFFEN ist. Im Winter steht der
    # Maeher wochenlang "bereit" in der Station, weil nichts ansteht - der
    # Hinweis "seit 12 Tagen nicht gemaeht (bereit)" war dann nur Laerm
    # (27.12.2026). Offen heisst: er steht pausiert (19) oder in der Ladepause
    # (39), oder der Fortschritt des Auftrags liegt zwischen 0 und 100 %.
    # Genau das ist der Fall, fuer den der Hinweis gebaut wurde (nach Regen
    # tagelang "pausiert"). attr idleAlertMode immer = altes Verhalten.
    my $mode = AttrVal($name, "idleAlertMode", "unfertig");
    my $pct  = defined($data->{mow_percent}) ? $data->{mow_percent} : ReadingsVal($name, "mow_percent", 0);
    $pct = 0 if (!defined($pct) || $pct !~ /^\d+(?:\.\d+)?$/);
    my $offen = ($work_state == 19 || $work_state == 39 || ($pct > 0 && $pct < 100)) ? 1 : 0;
    my $alert = "";
    if (!$mowing && $limit > 0 && $idle_h >= $limit && ($mode eq "immer" || $offen)) {
        $alert = sprintf("seit %s nicht gem\xc3\xa4ht (%s)",
                         Mammotion_Dauer($now - time_str2num($last_mow)), $work_text);
    }

    # Pausiert draussen (nicht in der Station): z. B. Abladestelle nicht
    # erreichbar (Fehler 1215, 31.10.2026) - der Fehlercode selbst kommt beim
    # kurzen Polling nicht an, der Zustand schon. pause_alert wird Klartext,
    # sobald "pausiert" + "nicht laden" laenger als attr pauseAlertMinutes
    # (Standard 15, 0 = aus) anhaelt; sonst leer.
    my $since_num = ($work_text ne $prev_state || ReadingsVal($name, "work_state_since", "") eq "")
                  ? $now : time_str2num(ReadingsVal($name, "work_state_since", FmtDateTime($now)));
    my $p_limit = AttrVal($name, "pauseAlertMinutes", 15);
    my $p_alert = "";
    if ($work_state == 19 && $charge_state == 0 && $p_limit > 0
        && ($now - $since_num) >= $p_limit * 60) {
        my $bat_txt = defined($battery) ? $battery : ReadingsVal($name, "battery", "?");
        $p_alert = sprintf("steht seit %s pausiert drau\xc3\x9fen (Akku %s %%)",
                           Mammotion_Dauer($now - $since_num), $bat_txt);
    }

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "battery",      $battery) if (defined($battery));
    readingsBulkUpdate($hash, "charge_state", $charge_text);
    readingsBulkUpdate($hash, "work_state",   $work_text);
    readingsBulkUpdate($hash, "work_state_since", FmtDateTime($now))
        if ($work_text ne $prev_state || ReadingsVal($name, "work_state_since", "") eq "");
    readingsBulkUpdate($hash, "last_mowing",  $last_mow);
    readingsBulkUpdate($hash, "idle_hours",   sprintf("%.1f", $idle_h));
    readingsBulkUpdate($hash, "idle_alert",   $alert);
    readingsBulkUpdate($hash, "pause_alert",  $p_alert);

    # Zusatzinfos ab Helper 1.8.0 / pymammotion 0.10.x - nur wenn geliefert.
    if (defined($data->{last_status})) {
        my $ls = $data->{last_status};
        readingsBulkUpdate($hash, "last_work_state", $work_texts{$ls} // "unbekannt ($ls)");
    }
    if (defined($data->{self_check_status})) {
        my $sc = $data->{self_check_status};
        readingsBulkUpdate($hash, "self_check_status", $sc);
        readingsBulkUpdate($hash, "block_reason", Mammotion_BlockReason($sc));
    }
    readingsBulkUpdate($hash, "mow_percent", $data->{mow_percent}) if (defined($data->{mow_percent}));
    if (ref($data->{error_codes}) eq "ARRAY") {
        my @ec = @{$data->{error_codes}};
        readingsBulkUpdate($hash, "error_codes", @ec ? join(",", @ec) : "");
        readingsBulkUpdate($hash, "error_text",  @ec ? ($data->{error_text} // "") : "");
        readingsBulkUpdate($hash, "error_time",
            ($data->{error_time} // 0) > 1_000_000_000 ? FmtDateTime($data->{error_time}) : "")
            if (@ec);
    }
    if (ref($data->{session}) eq "HASH") {
        my $s   = $data->{session};
        my $end = $s->{end} // 0;
        $end = int($end / 1000) if ($end > 100_000_000_000);   # ms -> s
        my $end_txt = $end > 1_000_000_000 ? FmtDateTime($end) : "";
        if ($end_txt ne "" && $end_txt ne ReadingsVal($name, "last_session_end", "")) {
            readingsBulkUpdate($hash, "last_session_end", $end_txt);
            readingsBulkUpdate($hash, "last_session_progress", $s->{progress} // 0);
            readingsBulkUpdate($hash, "last_interrupt",
                $s->{interrupted} ? Mammotion_InterruptText($s->{interrupt_type} // 0) : "kein Abbruch");
        }
    }

    readingsBulkUpdate($hash, "last_update",  $timestamp);
    readingsBulkUpdate($hash, "last_error",   "");
    readingsBulkUpdate($hash, "state",        "online");
    readingsEndUpdate($hash, 1);

    Log3($name, 4, "[$name] Status: Akku=" . ($battery // "$battery_raw (verworfen)") . "%, Arbeit=$work_text, Laden=$charge_text, "
                 . sprintf("seit %.1f h nicht gemaeht", $idle_h) . ($alert ? " -> HINWEIS" : ""));
}

# self_check_status -> Klartext. Quelle: pymammotion 0.10.13 (report_info.py,
# mowing_modes.py): "0/10 none, 20 rain, 23 non-working hours, 34 rain
# protection". Weitere Codes sind dort nicht dokumentiert -> Rohwert.
sub Mammotion_BlockReason {
    my ($c) = @_;
    my %t = (0 => "", 10 => "", 20 => "Regen", 23 => "ausserhalb Arbeitszeit",
             34 => "Regenschutz aktiv");
    return exists($t{$c}) ? $t{$c} : "Code $c";
}

# WorkInterruptType (pymammotion 0.10.13 enums.py, Quelle laut Bibliothek: APK
# TaskInterruptType). Uebersetzt, wo die Bedeutung eindeutig ist; sonst der
# Enum-Name, damit nichts erfunden wird.
sub Mammotion_InterruptText {
    my ($c) = @_;
    my %t = (
        0  => "kein Abbruch",
        1  => "manuell pausiert",
        2  => "Fahrwerk manuell gesperrt",
        3  => "Messer blockiert (manuell)",
        4  => "festgefahren (manuell)",
        5  => "ausserhalb der Grenze (manuell)",
        6  => "manuell zur Station",
        7  => "schlechte Positionierung",
        8  => "Akku niedrig",
        9  => "Stossfaenger getrennt",
        10 => "Pause wegen Akku niedrig",
        11 => "vorgegebener Fortschritt erreicht",
        12 => "FORECAST_POWER_OFF_MANUALLY",
        13 => "FORECAST_POSITIONING_AUTO",
        14 => "FORECAST_LOW_BATTERY_MANUALLY",
        15 => "FORECAST_PAUSING_MANUALLY",
        16 => "FORECAST_POSITIONING_AUTO_16",
        18 => "FORECAST_CONTINUE_TIME",
        19 => "FORECAST_CONTINUE_TIME_BY_MANUAL",
        20 => "Messer blockiert (manuell)",
        21 => "festgefahren (manuell)",
    );
    return ($t{$c} // "unbekannt") . " ($c)";
}

# Sekunden -> "35 min" / "7 Std." / "3 Tagen" (Dativ, weil es hinter "seit" steht).
sub Mammotion_Dauer {
    my ($sek) = @_;
    $sek = 0 if ($sek < 0);
    return sprintf("%d min", int($sek / 60 + 0.5))        if ($sek < 3600);
    return sprintf("%d Std.", int($sek / 3600 + 0.5))     if ($sek < 48 * 3600);
    return sprintf("%d Tagen", int($sek / 86400 + 0.5));
}

sub Mammotion_ProcessDevices {
    my ($hash, $json_data, $timestamp) = @_;
    my $name = $hash->{NAME};

    my @devices = @{$json_data->{devices} // []};

    if (!@devices) {
        Log3($name, 3, "[$name] Keine Geraete gefunden.");
        readingsSingleUpdate($hash, "state", "no_devices", 1);
        return;
    }

    my $targetName = $hash->{DEVICE_NAME} // "";
    my $device;

    if ($targetName) {
        ($device) = grep {
            lc($_->{device_name}) eq lc($targetName) ||
            lc($_->{iot_id})      eq lc($targetName)
        } @devices;
        if (!$device) {
            Log3($name, 3, "[$name] Geraet '$targetName' nicht gefunden, nehme erstes.");
        }
    }
    $device //= $devices[0];

    $hash->{IOT_ID} = $device->{iot_id} // "";

    readingsBeginUpdate($hash);

    my $i = 0;
    for my $d (@devices) {
        my $p = "device_${i}";
        readingsBulkUpdate($hash, "${p}_name",   $d->{device_name} // "");
        readingsBulkUpdate($hash, "${p}_type",   $d->{device_type} // "");
        readingsBulkUpdate($hash, "${p}_iot_id", $d->{iot_id}      // "");
        readingsBulkUpdate($hash, "${p}_status",
            ($d->{status} == 1) ? "online" : "offline");
        $i++;
    }

    readingsBulkUpdate($hash, "device_count",     scalar @devices);
    readingsBulkUpdate($hash, "device_name",      $device->{device_name} // "");
    readingsBulkUpdate($hash, "device_type",      $device->{device_type} // "");
    readingsBulkUpdate($hash, "iot_id",           $device->{iot_id}      // "");
    readingsBulkUpdate($hash, "device_id",        $device->{device_id}   // "");
    readingsBulkUpdate($hash, "series",           $device->{series}      // "");
    readingsBulkUpdate($hash, "generation",       $device->{generation}  // 0);
    readingsBulkUpdate($hash, "active_time",      $device->{active_time} // "");
    readingsBulkUpdate($hash, "device_list_json", encode_json(\@devices));
    readingsBulkUpdate($hash, "last_update",      $timestamp);
    readingsBulkUpdate($hash, "last_error",       "");

    my $status_num = $device->{status} // 0;
    my $state_str  = ($status_num == 1) ? "online" : "offline";
    readingsBulkUpdate($hash, "status", $status_num);
    readingsBulkUpdate($hash, "state",  $state_str);
    readingsEndUpdate($hash, 1);

    Log3($name, 3, "[$name] Update OK. $i Geraet(e). Aktiv: ${\ $device->{device_name}} ($state_str) IoT-ID: ${\ $hash->{IOT_ID}};");

    # Automatically fetch device status shortly after device update
    my $devName = $hash->{DEVICE_NAME} // $device->{device_name};
    my $iotId   = $hash->{IOT_ID};
    InternalTimer(gettimeofday() + 2, sub {
        Mammotion_SendCommand($hash, "get_status", $devName, $iotId);
    }, $hash, 0);
}

sub Mammotion_PythonTimeout {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    delete $hash->{helper};
    $hash->{RUNNING} = 0;
    RemoveInternalTimer($hash, "Mammotion_WatchdogReset");
    Log3($name, 2, "[$name] Timeout!");
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "last_error", "Timeout");
    readingsBulkUpdate($hash, "state",      "timeout");
    readingsEndUpdate($hash, 1);
}

sub Mammotion_WatchdogReset {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    if ($hash->{RUNNING}) {
        Log3($name, 2, "[$name] Watchdog: RUNNING-Flag war haengengeblieben, wird zurueckgesetzt!");
        BlockingKill($hash->{helper}) if defined($hash->{helper});
        delete $hash->{helper};
        $hash->{RUNNING} = 0;
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, "last_error", "Watchdog: Verbindung unterbrochen");
        readingsBulkUpdate($hash, "state",      "error");
        readingsEndUpdate($hash, 1);
    }
}

1;

=pod
=item device
=item summary Mammotion Rasenmaeher (Luba, Yuka) via Cloud-API
=item summary_DE Mammotion Rasenmaeher (Luba, Yuka) via Cloud-API

=begin html

<a name="Mammotion"></a>
<h3>Mammotion</h3>
<ul>
  Steuert Mammotion Rasenmaeher ueber die Cloud API.
  Benoetigt Python 3.13 mit pymammotion.<br><br>

  <b>Define:</b><br>
  <ul>
    <code>define &lt;name&gt; Mammotion &lt;account&gt; &lt;password&gt; [&lt;device_name&gt;]</code>
  </ul><br>

  <b>Set:</b>
  <ul>
    <li><code>update</code> - Geraete aktualisieren</li>
    <li><code>start</code> - Maehvorgang starten</li>
    <li><code>stop</code> - Stoppen</li>
    <li><code>pause</code> - Pausieren</li>
    <li><code>resume</code> - Weiter nach Pause</li>
    <li><code>return_home</code> - Zur Ladestation</li>
    <li><code>leave_dock</code> - Ladestation verlassen</li>
    <li><code>along_border</code> - Randmodus</li>
    <li><code>start_zone &lt;hash_oder_name&gt;</code> - Bestimmte Zone maehen (Hash oder Name)</li>
    <li><code>start_task &lt;id_oder_name&gt;</code> - Bestimmte Aufgabe starten (ID oder Name)</li>
    <li><code>task_collect &lt;id_oder_name&gt; &lt;m2&gt;</code> - Abladeintervall (Gras sammeln, in m&sup2;) einer
      gespeicherten Aufgabe setzen. Nur dieser Wert wird geaendert, alles andere (auch der Sammel-Modus) bleibt;
      danach wird die Aufgabe neu gelesen und geprueft, Ergebnis in <code>task_collect_result</code>.</li>
    <li><code>task_enabled &lt;id_oder_name&gt; 0|1</code> - Gespeicherte Aufgabe aus-/einschalten; sonst wie
      <code>task_collect</code> (nur das aktiv-Flag wird geaendert, Kontrolle danach).</li>
    <li><code>selectDevice &lt;name&gt;</code> - Geraet waehlen</li>
  </ul><br>

  <b>Get:</b>
  <ul>
    <li><code>devices</code> - Alle Geraete</li>
    <li><code>zones</code> - Verfuegbare Maehzonen abrufen</li>
    <li><code>tasks</code> - Verfuegbare Aufgaben abrufen</li>
    <li><code>status</code> - Status inkl. Zonen und Aufgaben</li>
  </ul><br>

  <b>Workflow Zonen-Maehen:</b><br>
  <ul>
    <li>1. <code>get &lt;name&gt; zones</code> - Zonen laden</li>
    <li>2. <code>set &lt;name&gt; start_zone &lt;hash_oder_name&gt;</code> - Zone starten</li>
  </ul>

  <b>Workflow Aufgaben:</b><br>
  <ul>
    <li>1. <code>get &lt;name&gt; tasks</code> - Aufgaben laden</li>
    <li>2. <code>set &lt;name&gt; start_task &lt;id_oder_name&gt;</code> - Aufgabe starten</li>
  </ul>

  <b>Attributes:</b><br>
  <ul>
    <li><code>disable 0|1</code> - Modul deaktivieren (1) oder aktivieren (0).
      Bei <code>disable 1</code> werden alle Timer gestoppt, laufende Prozesse beendet,
      <code>set</code>/<code>get</code>-Befehle blockiert und <code>state</code> auf <code>disabled</code> gesetzt.
      Bei <code>disable 0</code> startet das Polling nach 30 Sekunden neu.</li>
    <li><code>interval 60|120|300|600</code> - Polling-Intervall in Sekunden (Standard: 300)</li>
    <li><code>python_bin</code> - Pfad zum Python-Interpreter</li>
    <li><code>helper_script</code> - Pfad zum Python-Hilfsskript</li>
    <li><code>app_version</code> - Optionaler App-Version-Header fuer den
      Mammotion-Login. Standard: leer (= App-Version der installierten
      pymammotion-Version). Mammotion kann veraltete App-Versionen ablehnen;
      der Login scheitert dann mit
      <code>Attempt to decode JSON with unexpected mimetype</code>. In dem Fall
      hier eine aktuelle App-Version setzen, z.B.
      <code>Home Assistant,2.3.4.22</code> oder <code>NOT HA,2.3.4.22</code>.</li>
    <li><code>legacy_login 0|1</code> - Steuert den Cloud-Login fuer Befehle/Status.
      Bei <code>1</code> wird statt <code>login_v2</code> (<code>/oauth2/token</code>)
      der aeltere <code>login</code> (<code>/oauth/token</code>) verwendet und der
      <code>authorization_code</code> separat nachgeladen. Hilft, wenn der Cloud-Login
      mit <code>Account or password mismatch</code> scheitert, obwohl die
      Zugangsdaten korrekt sind (die Geraeteliste also funktioniert).</li>
    <li><code>pauseAlertMinutes &lt;minuten&gt;</code> - Ab so vielen Minuten
      "pausiert" ausserhalb der Station (Laden "nicht laden") wird
      <code>pause_alert</code> gesetzt. Standard 15, 0 = aus.</li>
    <li><code>idleAlertHours &lt;stunden&gt;</code> - Ab so vielen Stunden ohne
      Maehen wird das Reading <code>idle_alert</code> gefuellt (Standard 48,
      <code>0</code> = aus). Gedacht fuer den Fall, dass der Maeher nach Regen
      in <code>pausiert</code> stehen bleibt und tagelang nichts tut - ohne
      Fehler, mit vollem Akku.</li>
    <li><code>idleAlertMode unfertig|immer</code> (ab 1.13.0) - Wann
      <code>idle_alert</code> gefuellt wird. <code>unfertig</code> (Standard):
      nur, wenn ein Auftrag offen ist - der Maeher steht <code>pausiert</code>
      oder in der <code>ladepause</code>, oder <code>mow_percent</code> liegt
      zwischen 0 und 100. Steht er einfach <code>bereit</code>, weil nichts
      ansteht (Winter, Aufgaben aus), kommt kein Hinweis. <code>immer</code>:
      wie bis 1.12.0, allein nach der Zeit seit dem letzten Maehen.
      <code>idle_hours</code> zaehlt in beiden Faellen weiter.</li>
  </ul><br>

  <b>Readings zur Aktivitaet</b> (ab 1.8.0, je Status-Abfrage neu):<br>
  <ul>
    <li><code>work_state_since</code> - Zeitpunkt des letzten Zustandswechsels
      von <code>work_state</code></li>
    <li><code>last_mowing</code> - wann der Maeher zuletzt beim Maehen gesehen
      wurde (<code>maeht</code> oder <code>manuelles_m&auml;hen</code>). Ohne
      bekannten Wert zaehlt die Zeit ab der ersten Abfrage.</li>
    <li><code>idle_hours</code> - Stunden seit <code>last_mowing</code>, numerisch
      (z. B. FHEMVIZ: <code>attr &lt;name&gt; vizAlert idle_hours&gt;=48</code>)</li>
    <li><code>idle_alert</code> - Klartext wie <code>seit 3 Tagen nicht gem&auml;ht
      (pausiert)</code>, sobald <code>idle_hours</code> die Schwelle
      <code>idleAlertHours</code> erreicht und (ab 1.13.0) ein Auftrag offen
      ist, siehe <code>idleAlertMode</code>; sonst leer. Als Ausloeser fuer ein
      Notify: <code>define n_maeher notify &lt;name&gt;:idle_alert:.+ ...</code></li>
  </ul>
  Hinweis: das Polling-Intervall bestimmt, wie fein Maehen erkannt wird - mit
  <code>interval 600</code> kann ein Maehlauf unter 10 Minuten unbemerkt bleiben.
  <br><br>
  <b>Readings zu Sperr- und Abbruchgruenden</b> (ab 1.9.0, Helper 1.8.0; sinnvoll
  belegt erst mit pymammotion &ge; 0.10, sonst fehlen sie):<br>
  <ul>
    <li><code>last_work_state</code> - vorheriger Arbeitszustand laut Maeher</li>
    <li><code>self_check_status</code> / <code>block_reason</code> - was den Start
      verhindert (Rohwert / Klartext: Regen, ausserhalb Arbeitszeit,
      Regenschutz aktiv; unbekannte Codes als <code>Code n</code>; leer = nichts)</li>
    <li><code>mow_percent</code> - Fortschritt des laufenden Auftrags in %</li>
    <li><code>error_codes</code> / <code>error_text</code> / <code>error_time</code> -
      aktive Fehlercodes des Maehers (nur, wenn die Bibliothek sie liefert)</li>
    <li><code>last_session_end</code> / <code>last_session_progress</code> /
      <code>last_interrupt</code> - Ende, Fortschritt und Abbruchgrund des letzten
      Auftrags. Der Maeher meldet das nur einmal am Auftragsende; bei kurzem
      Polling wird es nicht zwingend gesehen.</li>
  </ul>
  <b>pause_alert</b> (ab 1.9.1) - Klartext wie <code>steht seit 35 min pausiert
  drau&szlig;en (Akku 87 %)</code>, sobald der Maeher laenger als
  <code>pauseAlertMinutes</code> pausiert und nicht laedt (z. B. Abladestelle nicht
  erreichbar); sonst leer. Fuer FHEMVIZ: <code>vizAlert pause_alert!=</code>.<br>
  Kommt der Statusreport innerhalb von 15 s nicht an, bleiben alle Werte
  unveraendert (Log Stufe 3 "kein Report") - frueher kamen dann Akku 0 und
  "nicht aktiv".
</ul>

=end html
=cut
