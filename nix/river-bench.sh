#!/bin/sh
# river-bench [turns] [nosd]
# Prints one "key value" line for each result, so two runs are easy to compare.
# It reads /proc with shell builtins, because a new process is slow here.
turns=${1:-2000}
sd=${2:-sd}

# Time since boot in units of 10 ms.
now() {
  read up rest < /proc/uptime
  t=${up%.*}${up#*.}
}
# CPU time since boot in units of 10 ms.
cpu() {
  read label user nice system idle iowait irq softirq rest < /proc/stat
  user=$((user + nice))
  idle=$((idle + iowait))
}

while read key sep value; do
  case "$key" in isa) echo "isa $value"; break ;; esac
done < /proc/cpuinfo
read release < /proc/sys/kernel/osrelease
echo "kernel $release"
while read key value unit; do
  case "$key" in
    MemTotal:) echo "mem_total_kb $value" ;;
    MemAvailable:) echo "mem_available_kb $value"; break ;;
  esac
done < /proc/meminfo

now
echo "uptime_s $((t / 100))"
cpu
all=$((user + system + idle + irq + softirq))
echo "boot_user_pct $((user * 100 / all))"
echo "boot_system_pct $((system * 100 / all))"
echo "boot_idle_pct $((idle * 100 / all))"
echo "boot_irq_pct $((irq * 100 / all))"
while read line; do
  case "$line" in
    *riscv-timer*)
      set -- $line
      echo "timer_irqs $2"
      echo "timer_irq_us $((irq * 10000 / $2))"
      ;;
  esac
done < /proc/interrupts

# A shell loop, which runs code that is larger than a small cache.
cpu
u0=$user s0=$system q0=$irq
now
t0=$t
i=0
while [ $i -lt $turns ]; do i=$((i + 1)); done
now
cpu
echo "loop_turns $turns"
echo "loop_wall_ms $(((t - t0) * 10))"
echo "loop_user_ms $(((user - u0) * 10))"
echo "loop_system_ms $(((system - s0) * 10))"
echo "loop_irq_ms $(((irq - q0) * 10))"
echo "loop_us_per_turn $(((t - t0) * 10000 / turns))"

# Divide, square root and conversions in the floating-point unit.
if command -v awk > /dev/null; then
  fp=$(awk 'BEGIN { print 1 / 3, sqrt(2), 2 ^ 0.5 * 3.7 }')
  if [ "$fp" = "0.333333 1.41421 5.23259" ]; then echo "fp ok"; else echo "fp bad: $fp"; fi
fi

# A copy inside memory, 1 MiB. The time includes the start of dd.
now
t0=$t
dd if=/dev/zero of=/dev/null bs=64k count=16 2> /dev/null
now
echo "mem_copy_ms $(((t - t0) * 10))"

# A read of 1 MiB from the SD card. It writes nothing.
if [ "$sd" != nosd ] && [ -r /dev/mmcblk0 ]; then
  now
  t0=$t
  dd if=/dev/mmcblk0 of=/dev/null bs=64k count=16 skip=100 2> /dev/null
  now
  echo "sd_read_ms $(((t - t0) * 10))"
fi
