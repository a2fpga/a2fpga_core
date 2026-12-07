# Build timestamp for hdl/datetime.svh (YYYYMMDDhhmmss). It is also what reseeds
# placement between rolls of identical source, so an explicit BUILD_DATETIME in
# the environment wins: tools/roll_farm.sh gives every parallel roll its own
# value, and a recorded seed reproduces a roll. Otherwise take the clock. Some
# gw_sh builds (e.g. the Linux Education 1.9.11.03 used in CI) ship a Tcl
# without the `clock` command; fall back to `exec date`, then zeros.
if {[info exists ::env(BUILD_DATETIME)] && [regexp {^\d{14}$} $::env(BUILD_DATETIME)]} {
    set now $::env(BUILD_DATETIME)
} elseif {[catch {clock format [clock seconds] -format "%Y%m%d%H%M%S"} now]} {
    if {[catch {string trim [exec date +%Y%m%d%H%M%S]} now]} {
        set now "00000000000000"
    }
}

# Output to a Verilog header file
set out_file "hdl/datetime.svh"
set fp [open $out_file "w"]
puts $fp "// Generated build timestamp"
puts $fp "`define BUILD_DATETIME \"$now\""
close $fp
