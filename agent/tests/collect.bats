#!/usr/bin/env bats
# Testy parsowania zbieranych metryk.

load helper

setup() { hz_test_setup; }

@test "uptime: sekundy całkowite" {
    run hz_uptime
    [ "$status" -eq 0 ]
    [ "$output" = "864123" ]
}

@test "load: trzy liczby" {
    run hz_load
    [ "$output" = "[0.42,0.38,0.31]" ]
}

@test "mem: pamięć i swap w kB" {
    run hz_mem
    [ "$(jq -c . <<< "$output")" = '{"total_kb":3884196,"available_kb":2201004,"swap_total_kb":102396,"swap_used_kb":10236}' ]
}

@test "brak /proc → null zamiast błędu" {
    HZ_PROC="$BATS_TEST_TMPDIR/nie-ma"
    run hz_uptime;  [ "$output" = "null" ]
    run hz_load;    [ "$output" = "null" ]
    run hz_mem;     [ "$output" = "null" ]
    run hz_raid;    [ "$output" = "null" ]
}

@test "temperatura: najwyższa strefa termiczna" {
    run hz_cpu_temp
    [ "$output" = "52.3" ]
}

@test "temperatura: fallback na vcgencmd (RPi)" {
    HZ_SYS="$BATS_TEST_TMPDIR/brak-sys"
    run hz_cpu_temp
    [ "$output" = "47.2" ]
}

@test "df: pomija spacje w ścieżce, bind mounty i liczy i-węzły" {
    run hz_disks
    [ "$status" -eq 0 ]
    mounts=$(jq -r '[.[].mount] | join(",")' <<< "$output")
    [ "$mounts" = "/,/boot/firmware,/mnt/backup,/mnt/nas" ]
    [ "$(jq '.[] | select(.mount == "/mnt/backup") | .used_b' <<< "$output")" = "1800359040614" ]
    [ "$(jq '.[] | select(.mount == "/mnt/backup") | .inodes_used_pct' <<< "$output")" = "12" ]
    [ "$(jq '.[] | select(.mount == "/boot/firmware") | .inodes_used_pct' <<< "$output")" = "null" ]
}

@test "df: filtr HZ_MOUNTS" {
    HZ_MOUNTS="/ /mnt/backup"
    run hz_disks
    [ "$(jq -r '[.[].mount] | join(",")' <<< "$output")" = "/,/mnt/backup" ]
}

@test "SMART: ATA, NVMe; dysk w standby pomijany i nie wybudzany" {
    run hz_smart_collect
    [ "$status" -eq 0 ]
    [ "$(jq length <<< "$output")" = "2" ]
    [ "$(jq -c '.[0]' <<< "$output")" = '{"device":"/dev/sda","passed":true,"temp_c":36,"power_on_hours":12034,"reallocated":3,"pending":0,"percentage_used":null}' ]
    [ "$(jq -c '.[1]' <<< "$output")" = '{"device":"/dev/nvme0","passed":false,"temp_c":41,"power_on_hours":3021,"reallocated":null,"pending":null,"percentage_used":7}' ]
    grep -q -- "-n standby -d sat /dev/sdb" "$HZ_TEST_LOG"
}

@test "SMART: lista dysków z konfiguracji z typem" {
    HZ_SMART_DEVICES="/dev/sda:sat"
    run hz_smart_collect
    [ "$(jq length <<< "$output")" = "1" ]
    grep -q -- "-d sat /dev/sda" "$HZ_TEST_LOG"
}

@test "SMART: dysk, który nie odpowiada, pomijany po HZ_SMART_TIMEOUT" {
    HZ_SMART_TIMEOUT=1
    export HZ_TEST_SMART_HANG="sda"
    SECONDS=0
    run hz_smart_collect
    [ "$SECONDS" -le 5 ]
    [ "$(jq -c 'map(.device)' <<< "$output")" = '["/dev/nvme0"]' ]
}

@test "SMART: wynik z cache przez HZ_SMART_INTERVAL" {
    run hz_smart
    [ -f "$HZ_STATE_DIR/smart.json" ]
    : > "$HZ_TEST_LOG"
    run hz_smart
    [ "$(jq length <<< "$output")" = "2" ]
    [ ! -s "$HZ_TEST_LOG" ]
}

@test "RAID: czysty raid1 i raid0" {
    run hz_parse_mdstat < "$FIXTURES/mdstat/clean"
    [ "$output" = '[{"name":"md0","state":"clean","degraded":false},{"name":"md1","state":"clean","degraded":false}]' ]
}

@test "RAID: zdegradowany" {
    run hz_parse_mdstat < "$FIXTURES/mdstat/degraded"
    [ "$output" = '[{"name":"md0","state":"degraded","degraded":true}]' ]
}

@test "RAID: odbudowa i macierz nieaktywna" {
    run hz_parse_mdstat < "$FIXTURES/mdstat/recovery"
    [ "$output" = '[{"name":"md0","state":"recovery","degraded":true},{"name":"md127","state":"inactive","degraded":true}]' ]
}

@test "RAID: brak macierzy" {
    run hz_parse_mdstat < "$FIXTURES/mdstat/none"
    [ "$output" = "null" ]
}

@test "RPi: get_throttled" {
    HZ_TEST_THROTTLED=0x50005 run hz_rpi
    [ "$output" = '{"throttled":"0x50005"}' ]
}

@test "IP: lista adresów" {
    run hz_ip
    [ "$output" = '["192.168.1.10","fd00::10"]' ]
}

@test "hz_json: błędny fragment zamieniany na null" {
    broken() { echo "{nie-json"; }
    run hz_json broken
    [ "$output" = "null" ]
}

@test "cpu: pierwsze uruchomienie zapisuje liczniki i zwraca null" {
    run hz_cpu
    [ "$output" = "null" ]
    [ "$(cat "$HZ_STATE_DIR/cpu.stat")" = "95200 80000 1500" ]
}

@test "cpu: wykorzystanie i iowait od poprzedniego odczytu" {
    # Różnica: razem 1200, idle 900, iowait 60 → praca 240 (20%), iowait 5%.
    echo "94000 79100 1440" > "$HZ_STATE_DIR/cpu.stat"
    run hz_cpu
    [ "$output" = '{"used_pct":20.0,"iowait_pct":5.0}' ]
    [ "$(cat "$HZ_STATE_DIR/cpu.stat")" = "95200 80000 1500" ]
}

@test "cpu: restart systemu albo stary odczyt → null" {
    echo "999999 900000 1500" > "$HZ_STATE_DIR/cpu.stat"
    run hz_cpu
    [ "$output" = "null" ]

    echo "94000 79100 1440" > "$HZ_STATE_DIR/cpu.stat"
    touch -d '-1 hour' "$HZ_STATE_DIR/cpu.stat"
    run hz_cpu
    [ "$output" = "null" ]
}

@test "cpu: brak /proc/stat → null" {
    HZ_PROC="$BATS_TEST_TMPDIR/nie-ma"
    run hz_cpu
    [ "$output" = "null" ]
}

@test "cpu: idle cofnięty kosztem iowait (NOHZ) nie daje null" {
    # Różnica: razem 1200, idle -100, iowait +400 → bezczynność 300, praca 900 (75%), iowait 300 (25%).
    echo "94000 80100 1100" > "$HZ_STATE_DIR/cpu.stat"
    run hz_cpu
    [ "$output" = '{"used_pct":75.0,"iowait_pct":25.0}' ]
}

@test "polskie locale: liczby z kropką (poprawny JSON)" {
    locale -a 2> /dev/null | grep -qi '^pl_PL.utf-\?8$' || skip "brak locale pl_PL.UTF-8"
    export LANG=pl_PL.UTF-8 LC_ALL=pl_PL.UTF-8
    unset LC_NUMERIC
    . "$AGENT_DIR/lib/collect.sh"
    echo "94000 79100 1440" > "$HZ_STATE_DIR/cpu.stat"
    run hz_cpu
    [ "$output" = '{"used_pct":20.0,"iowait_pct":5.0}' ]
    run hz_cpu_temp
    [ "$output" = "52.3" ]
}

# sysfs: partycje sda1 i sdb1, LUKS dm-0 na sdb1, NVMe z przestrzenią nazw.
fake_block_sysfs() {
    HZ_SYS="$BATS_TEST_TMPDIR/sys"
    local d="$HZ_SYS/devices" c="$HZ_SYS/class/block"
    mkdir -p "$c" "$d/sda/sda1" "$d/sdb/sdb1" "$d/dm-0/slaves" "$d/nvme0n1/nvme0n1p2"
    touch "$d/sda/sda1/partition" "$d/sdb/sdb1/partition" "$d/nvme0n1/nvme0n1p2/partition"
    ln -s "$d/sdb/sdb1" "$d/dm-0/slaves/sdb1"
    ln -s "$d/sda" "$d/sda/sda1" "$d/sdb" "$d/sdb/sdb1" "$d/dm-0" "$d/nvme0n1" "$d/nvme0n1/nvme0n1p2" "$c/"
}

@test "dysk fizyczny: partycja, LUKS/LVM, NVMe, dowiązanie by-id" {
    fake_block_sysfs
    ln -s /dev/sdb "$BATS_TEST_TMPDIR/by-id"
    [ "$(hz_base_disks /dev/sda1)" = "sda" ]
    [ "$(hz_base_disks /dev/dm-0)" = "sdb" ]
    [ "$(hz_base_disks /dev/nvme0n1p2)" = "nvme0" ]
    [ "$(hz_base_disks /dev/nvme0)" = "nvme0" ]
    [ "$(hz_base_disks "$BATS_TEST_TMPDIR/by-id")" = "sdb" ]
    [ -z "$(hz_base_disks /mnt/backup)" ]
}

# Dysk sdb jako wolny: pierwszy skan (aktywny) albo z podanymi licznikami odczytów/zapisów.
slow_sdb() {
    HZ_SLOW_DISKS="/dev/sdb"
    echo "$1 0 0 0 $2 0 0 0 0 0 0" > "$HZ_SYS/devices/sdb/stat"
    hz_slow_scan
}

# sdb w fixture śpi; tu potrzebny dysk, który odpowiada.
awake_sdb() {
    cp -r "$FIXTURES/smart" "$BATS_TEST_TMPDIR/smart"
    cp "$FIXTURES/smart/sda.json" "$BATS_TEST_TMPDIR/smart/sdb.json"
    export HZ_TEST_SMART="$BATS_TEST_TMPDIR/smart"
}

@test "HZ_SLOW_DISKS: bezczynny dysk nietknięty, wysyłany ostatni stan bez temperatury" {
    fake_block_sysfs
    awake_sdb
    slow_sdb 100 200
    run hz_disks
    [ "$(jq -r '[.[].mount] | join(",")' <<< "$output")" = "/,/boot/firmware,/mnt/backup,/mnt/nas" ]
    run hz_smart
    [ "$(jq '.[] | select(.device == "/dev/sdb") | .temp_c' <<< "$output")" = "36" ]

    : > "$HZ_TEST_LOG"
    touch -d '-2 days' "$HZ_STATE_DIR"/*.json
    slow_sdb 100 200
    run hz_disks
    [ "$(jq '.[] | select(.mount == "/mnt/backup") | .used_b' <<< "$output")" = "1800359040614" ]
    run hz_smart
    [ "$(jq -c '.[] | select(.device == "/dev/sdb") | [.passed, .temp_c]' <<< "$output")" = "[true,null]" ]
    grep -q -- "/dev/sda" "$HZ_TEST_LOG"
    run grep -E "sdb|/mnt/backup" "$HZ_TEST_LOG"
    [ "$status" -eq 1 ]
}

@test "HZ_SLOW_DISKS: ruch na dysku → świeże df, SMART dopiero po HZ_SLOW_INTERVAL" {
    fake_block_sysfs
    awake_sdb
    slow_sdb 100 200
    run hz_smart
    : > "$HZ_TEST_LOG"

    slow_sdb 100 300
    run hz_disks
    run hz_smart
    grep -q "/mnt/backup" "$HZ_TEST_LOG"
    run grep "sdb" "$HZ_TEST_LOG"
    [ "$status" -eq 1 ]

    touch -d '-13 hours' "$HZ_STATE_DIR/slow-smart-sdb.json"
    slow_sdb 100 400
    run hz_smart
    grep -q -- "-n standby -d sat /dev/sdb" "$HZ_TEST_LOG"
}

@test "HZ_SLOW_DISKS: odmontowany dysk zachowuje zajętość, odłączony nie jest wolnym dyskiem" {
    fake_block_sysfs
    slow_sdb 100 200
    run hz_disks
    cp -r "$FIXTURES/proc" "$BATS_TEST_TMPDIR/proc"
    sed -i '/sdb1/d' "$BATS_TEST_TMPDIR/proc/self/mounts"
    HZ_PROC="$BATS_TEST_TMPDIR/proc"
    slow_sdb 150 200
    run hz_disks
    [ "$(jq 'map(select(.mount == "/mnt/backup")) | length' <<< "$output")" = "1" ]

    rm "$HZ_SYS/devices/sdb/stat"
    hz_slow_scan
    [ "${#HZ_SLOW_KEY[@]}" -eq 0 ]
}
