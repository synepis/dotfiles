#!/bin/bash
# usage: backlight.sh +5 | backlight.sh -5
d=$(echo /sys/class/backlight/*)
max=$(cat "$d/max_brightness"); 
cur=$(cat "$d/brightness")
inc=$((max * $1 / 100))
new=$((cur + inc))
 
[ "$new" -lt 1 ] && new=1; 
[ "$new" -gt "$max" ] && new=$max
 
echo "$new" > "$d/brightness"
